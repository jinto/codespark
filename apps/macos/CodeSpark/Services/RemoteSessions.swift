import Foundation

/// How a tab's `codespark-sessions remote` says it ended (`SessionHolder/remote.c`).
enum RemoteEnding: String {
    /// The shell is over.
    case ended
    /// The tab never had one.
    case closed
    /// It became an ordinary ssh tab: that server can't keep shells after all.
    case plain
}

/// Who can put a question about a server to the user.
@MainActor
protocol RemoteServerAsking: AnyObject {
    /// nil when it was waved away: nothing is remembered, and it is asked again.
    func mayKeepShells(on server: String, _ probe: RemoteHolder.Probe) async -> Bool?
    /// Said while a new tab waits for it; nil when it no longer does.
    func show(remoteActivity: String?)
    func show(remoteFailure: String)
}

/// Shells kept on servers, as the model sees them. Unlike local ones they can't be
/// looked at, so what is known about them is what this Mac wrote down: the ledger.
@MainActor
protocol RemoteSessionHolding: AnyObject {
    /// The machine that will keep a new tab's shell, installing what it needs. nil:
    /// open an ordinary ssh tab. A server nobody has answered for is asked about,
    /// if there is someone to ask.
    func prepare(_ info: SSHConnectionInfo, asking: (any RemoteServerAsking)?) async -> RemoteMachine?
    /// What the surface of a new tab runs. Written in the ledger before it returns.
    func open(_ id: String, on info: SSHConnectionInfo, machine: RemoteMachine, replaying: TerminalSnapshotViewData?) -> String?
    /// The same for a tab whose shell should be there. `folder` is where a new one
    /// starts if the server says it has none. nil if there is nothing to go back to.
    func reattach(_ id: String, in folder: String?, replaying: TerminalSnapshotViewData?) -> (command: String, info: SSHConnectionInfo)?
    /// Shells that should be running, by the ledger.
    func running() -> Set<String>
    /// Takes in what happened to the last run's tabs. Returns those that are over
    /// and must not come back.
    func settleLastRun() -> Set<String>
    /// Why the tab's surface ended, or nil when it just died. Can be heard once.
    func takeEnding(of id: String) -> RemoteEnding?
    /// The user closed the tab. Returns at once; what can't be delivered is kept.
    func end(_ id: String)
    /// The store has it that the tab is closed; until then it is remembered here.
    func rowIsClosed(_ id: String)
    /// Called with the tabs whose shells went with the helper.
    var shellsRemoved: ((Set<String>) -> Void)? { get set }
    /// Delivers what is owed to servers that could not be reached before.
    func deliverEnds()
    /// For quitting: comes back within three seconds.
    func finish(endingAll: Bool)
}

@MainActor
final class RemoteSessions: ObservableObject, RemoteSessionHolding {
    struct Entry: Codable, Equatable {
        /// `ssh://user@host:port/folder`
        var address: String
        var machine: RemoteMachine
        /// Its end is owed to the server.
        var isEnding = false
        /// The tab must not come back, even if the app dies before the store hears.
        var isClosed = false
        /// The server has ended it; only the store hasn't heard.
        var isOver = false
    }

    /// What the user said about a server, per machine: an address may lead to several.
    struct Answer: Codable, Equatable {
        var machine: RemoteMachine
        var isAllowed: Bool
    }

    private let directory: String
    private let defaults: UserDefaults
    private let holder: RemoteHolder
    private let helper: () -> URL?
    private var ledger: [String: Entry] { didSet { if ledger != oldValue { isSaved = save() } } }
    private var isSaved = true
    var shellsRemoved: ((Set<String>) -> Void)?
    /// Servers seen to have the helper in this run of the app.
    private var ready: [String: RemoteMachine] = [:]
    /// Servers not to be asked again in this run: they take no key, are not ours to
    /// run on, or would not take the helper. Each try is a wait before a new tab.
    private var passedOver: Set<String> = []
    private var preparing: [String: Task<RemoteMachine?, Never>] = [:]
    private var unreachableUntil: [String: Date] = [:]
    /// Allowed servers that were away a moment ago: tabs being restored don't each wait.
    private var awayUntil: [String: Date] = [:]
    private var delivering: Set<String> = []

    /// `store` as for `SessionHolders`: an app on a copy of the store has a ledger of
    /// its own, or it would end the real one's shells.
    init?(store: String, defaults: UserDefaults = .standard, holder: RemoteHolder, helper: @escaping () -> URL?, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard let directory = SessionHelper.socketDirectory(forStore: store, home: home),
              (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        else { return nil }
        self.directory = directory
        self.defaults = defaults
        self.holder = holder
        self.helper = helper
        let saved = try? Data(contentsOf: URL(fileURLWithPath: directory + "/remote.json"))
        ledger = saved.flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    private func save() -> Bool {
        do {
            try JSONEncoder().encode(ledger).write(to: URL(fileURLWithPath: directory + "/remote.json"), options: .atomic)
            return true
        } catch {
            NSLog("[CodeSpark] could not write down the shells on servers: \(error)")
            return false
        }
    }

    // MARK: - Servers

    static func server(_ info: SSHConnectionInfo) -> String {
        info.displayLabel + (info.port.map { ":\($0)" } ?? "")
    }

    private(set) var answers: [String: [Answer]] {
        get { defaults.data(forKey: StorageKeys.remoteHolderAnswers).flatMap { try? JSONDecoder().decode([String: [Answer]].self, from: $0) } ?? [:] }
        set {
            objectWillChange.send()
            defaults.set(try? JSONEncoder().encode(newValue), forKey: StorageKeys.remoteHolderAnswers)
        }
    }

    func prepare(_ info: SSHConnectionInfo, asking: (any RemoteServerAsking)?) async -> RemoteMachine? {
        guard defaults.bool(forKey: StorageKeys.keepsShellsRunning) else { return nil }
        let server = Self.server(info)
        // A new tab there is as good a sign as any that it can be reached.
        unreachableUntil[server] = nil
        deliverEnds()
        if let machine = ready[server] { return machine }
        if let already = preparing[server] { return await already.value }
        let task = Task { await self.machine(for: info, asking: asking) }
        preparing[server] = task
        let machine = await task.value
        preparing[server] = nil
        ready[server] = machine
        return machine
    }

    private func machine(for info: SSHConnectionInfo, asking: (any RemoteServerAsking)?) async -> RemoteMachine? {
        let server = Self.server(info)
        let known = answers[server] ?? []
        let allowed = known.filter(\.isAllowed)
        guard known.isEmpty || !allowed.isEmpty, !passedOver.contains(server) else { return nil }

        if asking == nil, let until = awayUntil[server], until > Date() { return nil }
        asking?.show(remoteActivity: "Checking \(server)…")
        defer { asking?.show(remoteActivity: nil) }
        var failure: Error?
        for answer in allowed {
            // Also fails when it is another machine that answers.
            do { try await holder.install(info, on: answer.machine); return answer.machine } catch { failure = error }
        }
        if let failure = failure as? RemoteHolder.Failure, failure.isUnreachable {
            awayUntil[server] = Date().addingTimeInterval(60)
            return nil
        }
        guard let asking else { return nil }

        guard let probe = await holder.probe(info) else {
            if allowed.isEmpty { passedOver.insert(server) }
            return nil
        }
        if let answer = known.first(where: { $0.machine == probe.machine }) {
            if answer.isAllowed, let failure { passOver(server, because: failure, telling: asking) }
            return nil
        }
        asking.show(remoteActivity: nil)
        guard let isAllowed = await asking.mayKeepShells(on: server, probe) else { return nil }
        if isAllowed {
            asking.show(remoteActivity: "Installing on \(server)…")
            do { try await holder.install(info, on: probe.machine) } catch {
                passOver(server, because: error, telling: asking)
                return nil
            }
        }
        answers[server, default: []].append(Answer(machine: probe.machine, isAllowed: isAllowed))
        return isAllowed ? probe.machine : nil
    }

    private func passOver(_ server: String, because error: Error, telling asking: any RemoteServerAsking) {
        passedOver.insert(server)
        asking.show(remoteFailure: "Shells can't be kept running on \(server): \(error.localizedDescription) This tab is an ordinary one.")
    }

    // MARK: - What Settings does

    func setAllowed(_ isAllowed: Bool, on server: String, machine: RemoteMachine) {
        guard let index = answers[server]?.firstIndex(where: { $0.machine == machine }) else { return }
        answers[server]?[index].isAllowed = isAllowed
        ready[server] = nil
        passedOver.remove(server)
    }

    /// How many shells this Mac has running there.
    func runningCount(on machine: RemoteMachine) -> Int {
        ledger.values.filter { $0.machine == machine && !$0.isEnding }.count
    }

    /// Ends this Mac's shells there and takes the helper off. Their tabs close.
    func removeHelper(from server: String, machine: RemoteMachine) async throws {
        guard let info = SSHConnectionInfo(uri: "ssh://" + server) else { return }
        let ids = ledger.filter { $0.value.machine == machine }.map(\.key)
        try await holder.remove(from: info, machine: machine, ending: ids)
        for id in ids { ledger[id]?.isEnding = true; ledger[id]?.isClosed = true; ledger[id]?.isOver = true }
        drop(machine, from: server)
        // Not left to the relays: one that is away now would wait for a helper that is gone.
        shellsRemoved?(Set(ids))
    }

    /// For a server that will never answer again: what is owed to it goes too.
    func forget(_ server: String, machine: RemoteMachine) {
        ledger = ledger.filter { !($0.value.machine == machine && $0.value.isEnding) }
        drop(machine, from: server)
    }

    private func drop(_ machine: RemoteMachine, from server: String) {
        let left = (answers[server] ?? []).filter { $0.machine != machine }
        answers[server] = left.isEmpty ? nil : left
        ready[server] = nil
        passedOver.remove(server)
    }

    // MARK: - Tabs

    func open(_ id: String, on info: SSHConnectionInfo, machine: RemoteMachine, replaying screen: TerminalSnapshotViewData?) -> String? {
        guard helper() != nil else { return nil }
        ledger[id] = Entry(address: info.uri, machine: machine)
        // A shell nobody wrote down is lost at the next launch.
        guard isSaved else { ledger[id] = nil; return nil }
        return command(for: id, on: info, machine: machine, isReattaching: false, replaying: screen)
    }

    func reattach(_ id: String, in folder: String?, replaying screen: TerminalSnapshotViewData?) -> (command: String, info: SSHConnectionInfo)? {
        guard let entry = ledger[id], !entry.isEnding, var info = SSHConnectionInfo(uri: entry.address) else { return nil }
        if let folder, !folder.isEmpty { info.remotePath = folder }
        return command(for: id, on: info, machine: entry.machine, isReattaching: true, replaying: screen).map { ($0, info) }
    }

    private func command(for id: String, on info: SSHConnectionInfo, machine: RemoteMachine, isReattaching: Bool, replaying screen: TerminalSnapshotViewData?) -> String? {
        guard let helper = helper() else { return nil }
        unlink(endingPath(id))
        let terminfo = RemoteTerminfo.bundledSourceBase64
        var words = [helper.path, "remote"]
        if isReattaching { words.append("--reattach") }
        if let file = screen.flatMap({ RestoredScreenReplay.file(for: $0) }) { words += ["--replay", file] }
        words += [directory, id,
                  holder.command(for: id, on: info, machine: machine, installingTerminfo: terminfo),
                  info.sshCommand(installingTerminfo: terminfo)]
        return words.map(RemoteShell.quoted).joined(separator: " ")
    }

    func running() -> Set<String> { Set(ledger.filter { !$0.value.isEnding }.keys) }

    // MARK: - Ending

    private func endingPath(_ id: String) -> String { "\(directory)/\(id).ended" }

    func takeEnding(of id: String) -> RemoteEnding? {
        guard let text = try? String(contentsOfFile: endingPath(id), encoding: .utf8) else { return nil }
        unlink(endingPath(id))
        let ending = RemoteEnding(rawValue: text)
        switch ending {
        case .ended:
            isOver(id)
        case .closed, .plain:
            // It may have got as far as starting one before it gave up.
            if let entry = ledger[id] {
                ledger[id]?.isEnding = true
                if ending == .plain, let info = SSHConnectionInfo(uri: entry.address) { ready[Self.server(info)] = nil }
            }
            deliverEnds()
        case nil: break
        }
        return ending
    }

    func settleLastRun() -> Set<String> {
        var over = Set(ledger.filter(\.value.isClosed).keys)
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] where file.hasSuffix(".ended") {
            let id = String(file.dropLast(6))
            // Quit and End All ends shells whose tabs are to come back.
            let wasRunning = ledger[id]?.isEnding == false
            if takeEnding(of: id) == .ended, wasRunning { over.insert(id) }
        }
        return over
    }

    func end(_ id: String) {
        guard ledger[id] != nil else { return }
        ledger[id]?.isEnding = true
        ledger[id]?.isClosed = true
        // One the user just closed is worth another try.
        if let entry = ledger[id], let info = SSHConnectionInfo(uri: entry.address) { unreachableUntil[Self.server(info)] = nil }
        deliverEnds()
    }

    private func isOver(_ id: String) {
        if ledger[id]?.isClosed == true { ledger[id]?.isOver = true } else { ledger[id] = nil }
    }

    func rowIsClosed(_ id: String) {
        if ledger[id]?.isOver == true { ledger[id] = nil } else { ledger[id]?.isClosed = false }
    }

    private struct Batch { let server: String; let info: SSHConnectionInfo; let machine: RemoteMachine; var ids: [String] }

    /// One connection per server, however many tabs were closed.
    private func batches() -> [Batch] {
        var found: [String: Batch] = [:]
        for (id, entry) in ledger where entry.isEnding && !entry.isOver {
            guard let info = SSHConnectionInfo(uri: entry.address) else { continue }
            let server = Self.server(info)
            found["\(server) \(entry.machine.id)", default: Batch(server: server, info: info, machine: entry.machine, ids: [])].ids.append(id)
        }
        return Array(found.values)
    }

    func deliverEnds() {
        for batch in batches() {
            let key = "\(batch.server) \(batch.machine.id)"
            guard !delivering.contains(key), unreachableUntil[batch.server].map({ $0 < Date() }) ?? true else { continue }
            delivering.insert(key)
            Task {
                let ended = await holder.end(batch.ids, on: batch.info, machine: batch.machine)
                delivering.remove(key)
                ended.forEach(isOver)
                if ended.count < batch.ids.count {
                    unreachableUntil[batch.server] = Date().addingTimeInterval(600)
                } else {
                    deliverEnds()   // closed while this was on its way
                }
            }
        }
    }

    func finish(endingAll: Bool) {
        guard endingAll else { return }
        for id in running() { ledger[id]?.isEnding = true }
        let holder = holder
        let done = Box()
        let group = DispatchGroup()
        for batch in batches() {
            group.enter()
            Task.detached {
                done.add(await holder.end(batch.ids, on: batch.info, machine: batch.machine, timeout: 3))
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 3)
        done.ids.forEach(isOver)
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var found: Set<String> = []
        var ids: Set<String> { lock.withLock { found } }
        func add(_ more: Set<String>) { lock.withLock { found.formUnion(more) } }
    }
}
