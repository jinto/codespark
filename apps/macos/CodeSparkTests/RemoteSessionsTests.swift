import XCTest
@testable import CodeSpark

/// Tabs whose shells live on a server, seen from the model.
@MainActor
final class RemoteTabTests: XCTestCase {
    @MainActor
    private final class FakeRemote: RemoteSessionHolding {
        var machine: RemoteMachine?
        var runningIDs: Set<String> = []
        var over: Set<String> = []
        var endings: [String: RemoteEnding] = [:]
        var canStart = true
        private(set) var asked: [Bool] = []
        private(set) var replayed: [TerminalSnapshotViewData?] = []
        private(set) var ended: [String] = []
        private(set) var finished: [Bool] = []

        func prepare(_ info: SSHConnectionInfo, asking: (any RemoteServerAsking)?) async -> RemoteMachine? {
            asked.append(asking != nil)
            if let question, let asking { return await asking.mayKeepShells(on: "box", question) == true ? machine : nil }
            return machine
        }
        var question: RemoteHolder.Probe?
        func open(_ id: String, on info: SSHConnectionInfo, machine: RemoteMachine, replaying: TerminalSnapshotViewData?) -> String? {
            guard canStart else { return nil }
            runningIDs.insert(id); replayed.append(replaying)
            return "open \(id) at \(info.remotePath ?? "-")"
        }
        func reattach(_ id: String, in folder: String?, replaying: TerminalSnapshotViewData?) -> (command: String, info: SSHConnectionInfo)? {
            guard canStart, runningIDs.contains(id) else { return nil }
            replayed.append(replaying)
            return ("reattach \(id) at \(folder ?? "-")", SSHConnectionInfo(host: "box", remotePath: folder))
        }
        func running() -> Set<String> { runningIDs }
        func settleLastRun() -> Set<String> { over }
        func takeEnding(of id: String) -> RemoteEnding? {
            guard let ending = endings.removeValue(forKey: id) else { return nil }
            runningIDs.remove(id)
            return ending
        }
        func end(_ id: String) { ended.append(id); runningIDs.remove(id) }
        func deliverEnds() {}
        private(set) var closedRows: [String] = []
        func rowIsClosed(_ id: String) { closedRows.append(id) }
        var shellsRemoved: ((Set<String>) -> Void)?
        func finish(endingAll: Bool) { finished.append(endingAll) }
    }

    private var hosts: [MockTerminalHost] = []
    private let remote = FakeRemote()
    private var core: MockProjectCoreClient!
    private let machine = RemoteMachine(id: "m", system: .linuxX86)

    private func model(live: [String] = [], interrupted: [String] = []) -> AppModel {
        let path = "ssh://box/srv"
        core = MockProjectCoreClient(
            summaries: [ProjectSummaryViewData(id: "p", name: "p", path: path, transport: "ssh", liveSessions: live.count, recentlyClosedSessions: 0,
                                               hasInterruptedSessions: !interrupted.isEmpty,
                                               liveSessionDetails: live.map { SessionSummary(id: $0, title: $0, targetLabel: "box", lastCwd: nil) })],
            details: [ProjectDetailViewData(id: "p", name: "p", path: path, transport: "ssh",
                                            liveSessions: live.map { SessionViewData(id: $0, title: $0, targetLabel: "box", lastCwd: "/srv/\($0)", workspacePath: path) },
                                            interruptedSessions: interrupted.map { SessionSummary(id: $0, title: $0, targetLabel: "box", lastCwd: "/srv/\($0)", workspacePath: path) })])
        return AppModel(core: core, terminalFactory: { [unowned self] _ in
            let host = MockTerminalHost()
            hosts.append(host)
            return host
        }, remoteSessions: remote)
    }

    private func openTab() async throws -> (AppModel, String) {
        remote.machine = machine
        let model = model()
        await model.load()
        await model.newSession()
        return (model, try XCTUnwrap(model.liveSessions.first?.id))
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    // MARK: - Opening

    func test_a_server_nobody_allowed_gets_the_same_command_as_ever() async throws {
        let model = model()
        await model.load()
        await model.newSession()
        let info = SSHConnectionInfo(host: "box", remotePath: "/srv")
        XCTAssertEqual(hosts.map(\.commands), [[info.sshCommand(installingTerminfo: RemoteTerminfo.bundledSourceBase64)]])
        XCTAssertEqual(remote.asked, [true])
        XCTAssertFalse(model.isHeld(sessionID: model.liveSessions[0].id))
    }

    func test_a_new_tab_on_an_allowed_server_is_kept() async throws {
        let (model, id) = try await openTab()
        XCTAssertEqual(hosts.map(\.commands), [["open \(id) at /srv"]])
        XCTAssertTrue(model.isHeld(sessionID: id))
    }

    func test_a_helper_that_cannot_be_set_up_leaves_an_ordinary_tab() async throws {
        remote.canStart = false
        let (model, id) = try await openTab()
        XCTAssertTrue(hosts[0].commands[0]?.hasPrefix("ssh ") == true)
        XCTAssertFalse(model.isHeld(sessionID: id))
    }

    /// `remote` always has a child, ssh: judged by it, the tab would be busy for good.
    func test_a_remote_tab_is_not_judged_by_its_processes() async throws {
        let (model, id) = try await openTab()
        XCTAssertNil(model.shellPID(of: id))
    }

    func test_the_question_waits_and_the_tab_opens_where_it_was_asked_for() async throws {
        remote.machine = machine
        remote.question = RemoteHolder.Probe(machine: RemoteMachine(id: "m", system: .mac), endsShellsAtLogout: true)
        let model = model()
        await model.load()
        let opening = Task { await model.newSession() }
        await settle { model.remoteQuestion != nil }
        XCTAssertEqual(model.remoteQuestion?.title, "Keep shells running on box?")
        XCTAssertTrue(model.remoteQuestion?.message.contains("on its own screen") == true)
        XCTAssertTrue(model.remoteQuestion?.message.contains("log out") == true)
        XCTAssertTrue(hosts.isEmpty, "a shell was started before the answer")
        await model.selectProject(id: nil)
        model.answerRemoteQuestion(true)
        await opening.value
        XCTAssertNil(model.remoteQuestion)
        XCTAssertEqual(core.startedSessions.count, 1)
        XCTAssertEqual(hosts.count, 1)
        XCTAssertTrue(model.liveSessions.isEmpty, "it landed on the screen the user had moved to")
        model.answerRemoteQuestion(false)   // a second click as it closes
    }

    // MARK: - The next launch

    func test_running_shells_keep_their_rows_and_are_attached_to() async {
        remote.runningIDs = ["a"]
        let model = model(live: ["a"])
        core.onLatestSnapshot = {}
        await model.load()
        XCTAssertEqual(core.reconciledRunning, [["a"]])
        XCTAssertEqual(hosts.map(\.commands), [["reattach a at /srv/a"]])
        XCTAssertEqual(hosts.map(\.initialInputs), [[nil]])
        XCTAssertEqual(model.liveSessions.map(\.id), ["a"])
        XCTAssertEqual(model.activeSessionID, "a")
        XCTAssertNil(model.pendingSSHReconnectProjectID)
        XCTAssertEqual(model.mainAreaContent, .terminals)
    }

    func test_tabs_that_were_not_kept_are_restored_beside_them() async {
        remote.runningIDs = ["a"]
        let model = model(live: ["a"], interrupted: ["b"])
        await model.load()
        XCTAssertEqual(model.liveSessions.count, 2)
        XCTAssertEqual(hosts.count, 2)
        XCTAssertTrue(hosts[1].commands[0]?.hasPrefix("ssh ") == true)
        XCTAssertEqual(remote.asked, [false], "restoring must not put up a question")
    }

    func test_a_restored_tab_is_kept_where_that_was_allowed() async throws {
        remote.machine = machine
        let model = model(interrupted: ["b"])
        await model.load()
        let id = try XCTUnwrap(model.liveSessions.first?.id)
        XCTAssertEqual(hosts.map(\.commands), [["open \(id) at /srv/b"]])
        XCTAssertEqual(remote.replayed.count, 1)
    }

    func test_tabs_that_are_over_do_not_come_back() async {
        remote.over = ["gone"]
        let model = model()
        await model.load()
        XCTAssertEqual(core.consumedInterruptedSessions, ["gone"])
        XCTAssertEqual(remote.closedRows, ["gone"])
    }

    func test_shells_without_a_row_are_offered_not_ended() async {
        remote.runningIDs = ["stray"]
        let model = model()
        await model.load()
        XCTAssertEqual(model.straySessionIDs, ["stray"])
        XCTAssertTrue(remote.ended.isEmpty)
        model.endStraySessions()
        XCTAssertEqual(remote.ended, ["stray"])
    }

    // MARK: - Ending

    func test_a_tab_whose_shell_ended_closes() async throws {
        for ending in [RemoteEnding.ended, .closed] {
            hosts = []
            let (model, id) = try await openTab()
            remote.endings[id] = ending
            XCTAssertTrue(model.surfaceProcessDidExit(sessionID: id))
            await settle { model.liveSessions.isEmpty }
            XCTAssertTrue(model.liveSessions.isEmpty, "\(ending)")
            XCTAssertTrue(hosts[0].commands.count == 1 && hosts.count == 1, "\(ending): opened something else")
        }
    }

    func test_a_tab_that_became_ordinary_ends_like_one() async throws {
        let (model, id) = try await openTab()
        remote.endings[id] = .plain
        XCTAssertFalse(model.surfaceProcessDidExit(sessionID: id), "Ghostty has to say why ssh ended")
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
        model.surfaceAskedToClose(sessionID: id)
        XCTAssertTrue(model.liveSessions.isEmpty)
    }

    /// Never the way back a local tab has, which opens a shell on this Mac.
    func test_a_relay_that_was_killed_attaches_again_and_gives_up_after_three() async throws {
        let (model, id) = try await openTab()
        for round in 1...3 {
            XCTAssertTrue(model.surfaceProcessDidExit(sessionID: id))
            await settle { hosts.count == round + 1 }
            XCTAssertEqual(hosts.last?.commands, ["reattach \(id) at /srv"])
        }
        XCTAssertTrue(model.surfaceProcessDidExit(sessionID: id))
        await settle { model.loadErrorMessage != nil }
        XCTAssertEqual(hosts.count, 4)
        XCTAssertTrue(model.loadErrorMessage?.contains("still running") == true)
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
    }

    func test_closing_ends_the_shell_and_quitting_does_not() async throws {
        let (model, id) = try await openTab()
        model.prepareToQuit()
        XCTAssertTrue(remote.ended.isEmpty)
        XCTAssertEqual(remote.finished, [false])
        hosts[0].finishClose(sessionID: id, snapshot: .fixture(lines: []), closeReason: .userClosed)
        XCTAssertEqual(remote.ended, [id])
    }

    func test_tabs_close_when_their_shells_went_with_the_helper() async throws {
        let (model, id) = try await openTab()
        remote.shellsRemoved?([id, "never shown"])
        XCTAssertTrue(model.liveSessions.isEmpty)
        await settle { core.closedSessionIDs.count == 2 }
        XCTAssertEqual(Set(core.closedSessionIDs), [id, "never shown"])
    }

    func test_ending_everything_on_quit_closes_no_tab() async throws {
        let (model, id) = try await openTab()
        model.endsSessionsOnQuit = true
        remote.endings[id] = .ended
        XCTAssertTrue(model.surfaceProcessDidExit(sessionID: id))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
        XCTAssertTrue(core.closedSessionIDs.isEmpty)
    }

    func test_closing_a_tab_that_was_never_shown_ends_its_shell() async {
        let model = model()
        await model.load()
        remote.runningIDs = ["elsewhere"]
        model.closeSession(id: "elsewhere")
        XCTAssertEqual(remote.ended, ["elsewhere"])
    }
}

/// The ledger, with a stand-in for ssh that answers for the server.
@MainActor
final class RemoteSessionsTests: XCTestCase {
    private var home: URL!
    private let info = SSHConnectionInfo(host: "box", user: "me", remotePath: "/srv")
    private let machine = RemoteMachine(id: "m1", system: .linuxX86)
    private var defaults: UserDefaults!
    private var suite = ""
    private let user = User()

    @MainActor
    private final class User: RemoteServerAsking {
        var answer: Bool?
        var questions: [String] = [], activity: [String?] = [], failures: [String] = []
        func mayKeepShells(on server: String, _ probe: RemoteHolder.Probe) async -> Bool? { questions.append("\(server) \(probe.machine.id)"); return answer }
        func show(remoteActivity: String?) { activity.append(remoteActivity) }
        func show(remoteFailure: String) { failures.append(remoteFailure) }
    }

    /// A Linux server that takes the helper, or fails to with `failing`.
    private func linux(_ id: String = "m1", failing: String? = nil) throws {
        try server("""
            script=$(tail -1 \(home.path)/asked | sed 's/.* //' | base64 -d)
            printf '\\n__CODESPARK_ANSWER__ '
            case "$script" in
              *'answer probe'*) printf 'probe\\nLinux\\nx86_64\\n\(id)\\nfits\\nKillUserProcesses=yes\\n';;
              *"= '\(id)' ]"*'answer missing'*) echo missing;;
              *"= '\(id)' ]"*) cat > /dev/null; \(failing.map { "printf 'failed\\n\($0)\\n'" } ?? "echo installed");;
              *) echo machine;;
            esac
            """)
    }

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: "/tmp/csrs-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        suite = "csrs-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.set(true, forKey: StorageKeys.keepsShellsRunning)
        try server("exit 255")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: home)
    }

    private func server(_ script: String) throws {
        let path = home.appendingPathComponent("ssh").path
        try "#!/bin/sh\necho \"$*\" | sed 's/.*-- //; s/ .*b64=/ /; s/;.*//' >> \(home.path)/asked\n\(script)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    /// The scripts the server was sent, decoded.
    private var asked: [String] {
        let lines = (try? String(contentsOf: home.appendingPathComponent("asked"), encoding: .utf8))?.split(separator: "\n") ?? []
        return lines.map { $0.split(separator: " ").last.flatMap { Data(base64Encoded: String($0)) }.map { String(decoding: $0, as: UTF8.self) } ?? "" }
    }

    private func sessions() throws -> RemoteSessions {
        let holder = RemoteHolder(ssh: home.appendingPathComponent("ssh").path, macHelper: { nil })
        return try XCTUnwrap(RemoteSessions(store: "/x/store", defaults: defaults, holder: holder,
                                            helper: { URL(fileURLWithPath: "/helper app/run") }, home: home))
    }

    private var folder: String { SessionHelper.socketDirectory(forStore: "/x/store", home: home)! }
    private func say(_ word: String, about id: String) throws { try word.write(toFile: "\(folder)/\(id).ended", atomically: true, encoding: .utf8) }
    private func settle(_ condition: () -> Bool) async { for _ in 0..<500 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) } }

    func test_a_shell_is_written_down_before_it_is_opened() throws {
        let command = try XCTUnwrap(sessions().open("a", on: info, machine: machine, replaying: nil))
        XCTAssertTrue(command.hasPrefix("'/helper app/run' 'remote' '\(folder)' 'a' "), command)
        XCTAssertFalse(command.contains("reattach"))
        XCTAssertEqual(try sessions().running(), ["a"], "the next run has to find it")
        let again = try XCTUnwrap(sessions().reattach("a", in: "/srv/deep", replaying: .fixture(lines: ["before"])))
        XCTAssertTrue(again.command.hasPrefix("'/helper app/run' 'remote' '--reattach' '--replay' "), again.command)
        XCTAssertEqual(again.info, SSHConnectionInfo(host: "box", user: "me", remotePath: "/srv/deep"))
        XCTAssertNil(try sessions().reattach("unknown", in: nil, replaying: nil))
    }

    func test_the_old_screen_is_a_file_only_the_user_can_read() throws {
        let path = try XCTUnwrap(RestoredScreenReplay.file(for: .fixture(lines: ["one", "two"]), directory: home.path))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(text.replacingOccurrences(of: "\r\n", with: "").contains(where: \.isNewline), text.debugDescription)
    }

    func test_what_the_relay_said_decides_what_is_owed() async throws {
        let sessions = try sessions()
        for id in ["over", "never", "plain", "died"] { _ = sessions.open(id, on: info, machine: machine, replaying: nil) }
        try say("ended", about: "over"); try say("closed", about: "never"); try say("plain", about: "plain")
        XCTAssertEqual(sessions.takeEnding(of: "over"), .ended)
        XCTAssertEqual(sessions.takeEnding(of: "never"), .closed)
        XCTAssertEqual(sessions.takeEnding(of: "plain"), .plain)
        XCTAssertNil(sessions.takeEnding(of: "died"))
        XCTAssertNil(sessions.takeEnding(of: "over"), "heard once")
        XCTAssertEqual(sessions.running(), ["died"])
        await settle { !asked.isEmpty }
        XCTAssertTrue(asked[0].contains("'never'") || asked[0].contains("'plain'"))
        XCTAssertFalse(asked.contains { $0.contains("'over'") }, "it is over; nothing is owed")
    }

    func test_the_last_runs_endings_are_settled_first() throws {
        let before = try sessions()
        for id in ["over", "plain", "shut", "alive"] { _ = before.open(id, on: info, machine: machine, replaying: nil) }
        before.end("shut")
        try say("ended", about: "over"); try say("plain", about: "plain")
        let after = try sessions()
        XCTAssertEqual(after.settleLastRun(), ["over", "shut"], "a tab that turned ordinary comes back like one")
        XCTAssertEqual(after.running(), ["alive"])
    }

    func test_an_end_that_cannot_be_delivered_is_kept_and_not_repeated_at_once() async throws {
        let sessions = try sessions()
        _ = sessions.open("a", on: info, machine: machine, replaying: nil)
        sessions.end("a")
        await settle { asked.count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        sessions.deliverEnds()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(asked.count, 1, "a server that is away must not be hammered")

        try server("printf '\\n__CODESPARK_ANSWER__ ended\\na\\n'")
        let next = try self.sessions()
        XCTAssertEqual(next.running(), [])
        next.deliverEnds()
        await settle { asked.count == 2 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(try self.sessions().settleLastRun(), ["a"], "ended there, but the store hasn't closed the tab")
        next.rowIsClosed("a")
        await settle { (try? Data(contentsOf: URL(fileURLWithPath: folder + "/remote.json"))) == Data("{}".utf8) }
        XCTAssertEqual(try String(contentsOfFile: folder + "/remote.json", encoding: .utf8), "{}")
    }

    func test_tabs_on_one_server_are_ended_in_one_trip() async throws {
        // As the relays do, whose shells end under them.
        try server("for i in a b c; do printf ended > '\(folder)'/$i.ended; done; printf '\\n__CODESPARK_ANSWER__ ended\\na\\nb\\nc\\n'")
        let sessions = try sessions()
        for id in ["a", "b", "c"] { _ = sessions.open(id, on: info, machine: machine, replaying: nil) }
        sessions.finish(endingAll: false)
        XCTAssertEqual(asked.count, 0)
        XCTAssertEqual(sessions.running().count, 3)
        sessions.finish(endingAll: true)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(try self.sessions().settleLastRun(), [], "those tabs come back with their screens")
        XCTAssertEqual(try String(contentsOfFile: folder + "/remote.json", encoding: .utf8), "{}")
    }

    func test_a_shell_that_cannot_be_written_down_is_not_opened() throws {
        let sessions = try sessions()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        XCTAssertNil(sessions.open("a", on: info, machine: machine, replaying: nil))
    }

    func test_restoring_many_tabs_waits_once_for_a_server_that_is_away() async throws {
        defaults.set(try JSONEncoder().encode(["me@box": [RemoteSessions.Answer(machine: machine, isAllowed: true)]]), forKey: StorageKeys.remoteHolderAnswers)
        let sessions = try sessions()
        for _ in 0..<3 { _ = await sessions.prepare(info, asking: nil) }
        XCTAssertEqual(asked.count, 1)
        _ = await sessions.prepare(info, asking: user)
        XCTAssertEqual(asked.count, 2, "a tab the user opens finds out for itself")
    }

    func test_quitting_does_not_wait_for_a_server_that_is_away() throws {
        try server("sleep 20")
        let sessions = try sessions()
        _ = sessions.open("a", on: info, machine: machine, replaying: nil)
        let start = Date()
        sessions.finish(endingAll: true)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertEqual(try self.sessions().running(), [], "still owed, and not attached to")
    }

    func test_nothing_is_prepared_with_the_setting_off_or_nobodys_leave() async throws {
        let sessions = try sessions()
        let unasked = await sessions.prepare(info, asking: nil)
        XCTAssertNil(unasked)
        defaults.set(false, forKey: StorageKeys.keepsShellsRunning)
        let off = await sessions.prepare(info, asking: user)
        XCTAssertNil(off)
        XCTAssertEqual(asked.count, 0)
    }

    func test_a_server_is_asked_about_once_and_the_answer_is_kept() async throws {
        try linux()
        user.answer = true
        let first = try await sessions().prepare(info, asking: user)
        XCTAssertEqual(first, machine)
        XCTAssertEqual(user.questions, ["me@box m1"])
        XCTAssertEqual(user.activity, ["Checking me@box…", nil, "Installing on me@box…", nil])
        let nextRun = try await sessions().prepare(info, asking: user)
        XCTAssertEqual(nextRun, machine)
        XCTAssertEqual(user.questions.count, 1)
    }

    func test_a_no_is_kept_and_costs_no_trip() async throws {
        try linux()
        user.answer = false
        let first = try await sessions().prepare(info, asking: user)
        XCTAssertNil(first)
        let trips = asked.count
        let nextRun = try await sessions().prepare(info, asking: user)
        XCTAssertNil(nextRun)
        XCTAssertEqual(user.questions.count, 1)
        XCTAssertEqual(asked.count, trips)
    }

    func test_waving_it_away_is_not_an_answer() async throws {
        try linux()
        let sessions = try sessions()
        for _ in 0..<2 { _ = await sessions.prepare(info, asking: user) }
        XCTAssertEqual(user.questions.count, 2)
        XCTAssertTrue(sessions.answers.isEmpty)
    }

    func test_two_tabs_at_once_ask_once() async throws {
        try linux()
        user.answer = true
        let sessions = try sessions()
        async let one = sessions.prepare(info, asking: user)
        async let two = sessions.prepare(info, asking: user)
        let both = await [one, two]
        XCTAssertEqual(both, [machine, machine])
        XCTAssertEqual(user.questions.count, 1)
    }

    func test_a_server_without_a_key_is_neither_asked_about_nor_waited_for_again() async throws {
        let sessions = try sessions()
        for _ in 0..<2 { _ = await sessions.prepare(info, asking: user) }
        XCTAssertEqual(user.questions, [])
        XCTAssertEqual(asked.count, 1)
    }

    func test_another_machine_at_an_allowed_address_is_asked_about() async throws {
        try linux()
        user.answer = true
        _ = try await sessions().prepare(info, asking: user)
        try linux("m2")
        let other = try await sessions().prepare(info, asking: user)
        XCTAssertEqual(other?.id, "m2")
        XCTAssertEqual(user.questions, ["me@box m1", "me@box m2"])
        let settled = try sessions()
        XCTAssertEqual(settled.answers["me@box"]?.map(\.machine.id), ["m1", "m2"])
        _ = await settled.prepare(info, asking: user)
        XCTAssertEqual(user.questions.count, 2, "once per machine")
    }

    func test_a_failed_install_is_told_once_and_not_remembered() async throws {
        try linux(failing: "No space left.")
        user.answer = true
        let sessions = try sessions()
        for _ in 0..<2 {
            let machine = await sessions.prepare(info, asking: user)
            XCTAssertNil(machine)
        }
        XCTAssertEqual(user.failures.count, 1)
        XCTAssertTrue(user.failures[0].contains("No space left."), user.failures[0])
        XCTAssertTrue(sessions.answers.isEmpty)
        XCTAssertNil(user.activity.last!, "the strip stays up")
    }

    func test_settings_change_and_forget_an_answer() async throws {
        try linux()
        user.answer = true
        let sessions = try sessions()
        _ = await sessions.prepare(info, asking: user)
        sessions.setAllowed(false, on: "me@box", machine: machine)
        let refused = await sessions.prepare(info, asking: user)
        XCTAssertNil(refused)
        for id in ["alive", "owed"] { _ = sessions.open(id, on: info, machine: machine, replaying: nil) }
        try server("exit 255")
        sessions.end("owed")
        sessions.forget("me@box", machine: machine)
        XCTAssertTrue(sessions.answers.isEmpty)
        XCTAssertEqual(sessions.running(), ["alive"], "forgetting a server ends nothing")
        let trips = asked.count
        sessions.deliverEnds()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertLessThanOrEqual(asked.count, trips + 1)
    }

    func test_removing_clears_the_books_only_when_the_server_did_it() async throws {
        try linux()
        user.answer = true
        let sessions = try sessions()
        _ = await sessions.prepare(info, asking: user)
        _ = sessions.open("a", on: info, machine: machine, replaying: nil)
        XCTAssertEqual(sessions.runningCount(on: machine), 1)
        try server("printf '\\n__CODESPARK_ANSWER__ foreign\\n'")
        do { try await sessions.removeHelper(from: "me@box", machine: machine); XCTFail("removed") } catch {}
        XCTAssertEqual(sessions.running(), ["a"])
        try server("printf '\\n__CODESPARK_ANSWER__ removed\\n'")
        var removed: Set<String> = []
        sessions.shellsRemoved = { removed = $0 }
        try await sessions.removeHelper(from: "me@box", machine: machine)
        XCTAssertEqual(removed, ["a"])
        XCTAssertEqual(sessions.running(), [])
        XCTAssertTrue(sessions.answers.isEmpty)
    }

    func test_an_allowed_server_is_checked_once_per_run() async throws {
        try server("printf '\\n__CODESPARK_ANSWER__ there\\n'")
        defaults.set(try JSONEncoder().encode(["me@box": [RemoteSessions.Answer(machine: machine, isAllowed: true)]]), forKey: StorageKeys.remoteHolderAnswers)
        let sessions = try sessions()
        async let one = sessions.prepare(info, asking: user)
        async let two = sessions.prepare(info, asking: nil)
        let both = await [one, two]
        XCTAssertEqual(both, [machine, machine])
        let later = await sessions.prepare(info, asking: user)
        XCTAssertEqual(later, machine)
        XCTAssertEqual(asked.count, 1)
    }
}
