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

/// Shells kept on servers, as the model sees them. Unlike local ones they can't be
/// looked at, so what is known about them is what this Mac wrote down: the ledger.
@MainActor
protocol RemoteSessionHolding: AnyObject {
    /// The machine that will keep a new tab's shell, installing what it needs. nil:
    /// open an ordinary ssh tab. Asks the user about a server only if `mayAsk`.
    func prepare(_ info: SSHConnectionInfo, mayAsk: Bool) async -> RemoteMachine?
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
    /// Delivers what is owed to servers that could not be reached before.
    func deliverEnds()
    /// For quitting: comes back within three seconds.
    func finish(endingAll: Bool)
}

@MainActor
final class RemoteSessions: RemoteSessionHolding {
    struct Entry: Codable, Equatable {
        /// `ssh://user@host:port/folder`
        var address: String
        var machine: RemoteMachine
        /// Its end is owed to the server.
        var isEnding = false
        /// The tab must not come back, even if the app dies before the store hears.
        var isClosed = false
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
    private var ledger: [String: Entry] { didSet { if ledger != oldValue { save() } } }
    /// Servers seen to have the helper in this run of the app.
    private var ready: [String: RemoteMachine] = [:]
    private var preparing: [String: Task<RemoteMachine?, Never>] = [:]
    private var unreachableUntil: [String: Date] = [:]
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

    private func save() {
        do {
            try JSONEncoder().encode(ledger).write(to: URL(fileURLWithPath: directory + "/remote.json"), options: .atomic)
        } catch {
            NSLog("[CodeSpark] could not write down the shells on servers: \(error)")
        }
    }

    // MARK: - Servers

    static func server(_ info: SSHConnectionInfo) -> String {
        info.displayLabel + (info.port.map { ":\($0)" } ?? "")
    }

    private(set) var answers: [String: [Answer]] {
        get { defaults.data(forKey: StorageKeys.remoteHolderAnswers).flatMap { try? JSONDecoder().decode([String: [Answer]].self, from: $0) } ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: StorageKeys.remoteHolderAnswers) }
    }

    func prepare(_ info: SSHConnectionInfo, mayAsk: Bool) async -> RemoteMachine? {
        guard defaults.bool(forKey: StorageKeys.keepsShellsRunning) else { return nil }
        let server = Self.server(info)
        // A new tab there is as good a sign as any that it can be reached.
        unreachableUntil[server] = nil
        deliverEnds()
        if let machine = ready[server] { return machine }
        if let already = preparing[server] { return await already.value }
        let task = Task { await self.machineAllowed(on: info) }
        preparing[server] = task
        let machine = await task.value
        preparing[server] = nil
        ready[server] = machine
        return machine
    }

    private func machineAllowed(on info: SSHConnectionInfo) async -> RemoteMachine? {
        for answer in answers[Self.server(info)] ?? [] where answer.isAllowed {
            // Also says no when it is another machine that answers.
            if (try? await holder.install(info, on: answer.machine)) != nil { return answer.machine }
        }
        return nil
    }

    // MARK: - Tabs

    func open(_ id: String, on info: SSHConnectionInfo, machine: RemoteMachine, replaying screen: TerminalSnapshotViewData?) -> String? {
        guard helper() != nil else { return nil }
        ledger[id] = Entry(address: info.uri, machine: machine)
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
            ledger[id] = nil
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
            if takeEnding(of: id) == .ended { over.insert(id) }
        }
        return over
    }

    func end(_ id: String) {
        guard ledger[id] != nil else { return }
        ledger[id]?.isEnding = true
        ledger[id]?.isClosed = true
        deliverEnds()
    }

    private struct Batch { let server: String; let info: SSHConnectionInfo; let machine: RemoteMachine; var ids: [String] }

    /// One connection per server, however many tabs were closed.
    private func batches() -> [Batch] {
        var found: [String: Batch] = [:]
        for (id, entry) in ledger where entry.isEnding {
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
                ended.forEach { ledger[$0] = nil }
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
        done.ids.forEach { ledger[$0] = nil }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var found: Set<String> = []
        var ids: Set<String> { lock.withLock { found } }
        func add(_ more: Set<String>) { lock.withLock { found.formUnion(more) } }
    }
}
