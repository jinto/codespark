import XCTest
@testable import CodeSpark

/// Tabs whose shells live in a holder, seen from the model. What the holder
/// itself does is tested where it lives (`SessionHolder/test.sh`).
@MainActor
final class HeldTabTests: XCTestCase {
    private final class FakeHolders: SessionHolding {
        var opensNewTabs = false
        var runningIDs: Set<String> = []
        var canStart = true
        private(set) var ended: [String] = []
        private(set) var watched: [String] = []
        private var listeners: [String: @MainActor (SessionEvent) -> Void] = [:]

        func running() -> Set<String> { runningIDs }
        func isRunning(_ id: String) -> Bool { runningIDs.contains(id) }
        func command(for id: String, attachOnly: Bool) -> String? {
            canStart ? (attachOnly ? "attach \(id)" : "open \(id)") : nil
        }
        func watch(_ id: String, _ listener: @escaping @MainActor (SessionEvent) -> Void) -> () -> Void {
            watched.append(id)
            listeners[id] = listener
            return {}
        }
        func end(_ id: String) { ended.append(id); runningIDs.remove(id) }
        func finish(endingAll: Bool) { if endingAll { runningIDs.sorted().forEach(end) } }
        @MainActor func say(_ event: SessionEvent, about id: String) { listeners[id]?(event) }
    }

    private var hosts: [MockTerminalHost] = []
    private let holders = FakeHolders()

    private func tab(_ id: String) -> SessionViewData {
        SessionViewData(id: id, title: id, targetLabel: "local", lastCwd: "/tmp/p", workspacePath: "/tmp/p")
    }

    private func model(live: [String] = [], interrupted: [String] = [], transport: String = "local",
                       core made: ((MockProjectCoreClient) -> Void)? = nil) -> AppModel {
        let path = transport == "ssh" ? "ssh://box/srv" : "/tmp/p"
        let core = MockProjectCoreClient(
            summaries: [ProjectSummaryViewData(id: "p", name: "p", path: path, transport: transport,
                                               liveSessions: live.count, recentlyClosedSessions: 0,
                                               hasInterruptedSessions: !interrupted.isEmpty,
                                               liveSessionDetails: live.map { SessionSummary(id: $0, title: $0, targetLabel: "local", lastCwd: nil) })],
            details: [ProjectDetailViewData(id: "p", name: "p", path: path, transport: transport,
                                            liveSessions: live.map(tab), interruptedSessions: interrupted.map {
                                                SessionSummary(id: $0, title: $0, targetLabel: "local", lastCwd: "/tmp/p", workspacePath: "/tmp/p")
                                            })])
        made?(core)
        let model = AppModel(core: core, terminalFactory: { [unowned self] _ in
            let host = MockTerminalHost()
            hosts.append(host)
            return host
        }, sessionHolders: holders)
        model.relayGrace = 0.05
        return model
    }

    // MARK: - Opening

    func test_with_the_setting_off_nothing_changes() async {
        let model = model()
        await model.load()
        await model.newSession()
        XCTAssertEqual(hosts.map(\.commands), [[nil]])
        XCTAssertTrue(holders.watched.isEmpty)
    }

    func test_a_new_local_tab_is_held() async throws {
        holders.opensNewTabs = true
        let model = model()
        await model.load()
        await model.newSession()
        let id = try XCTUnwrap(model.liveSessions.first?.id)
        XCTAssertEqual(hosts.map(\.commands), [["open \(id)"]])
    }

    func test_tabs_that_run_a_command_are_not_held() async {
        holders.opensNewTabs = true
        let model = model()
        await model.load()
        await model.newAgentSession(.claude)
        XCTAssertEqual(hosts.count, 1)
        XCTAssertFalse(hosts[0].commands[0]?.hasPrefix("open ") ?? true)
        XCTAssertTrue(holders.watched.isEmpty)
    }

    func test_no_helper_means_an_ordinary_tab() async {
        holders.opensNewTabs = true
        holders.canStart = false
        let model = model()
        await model.load()
        await model.newSession()
        XCTAssertEqual(hosts.map(\.commands), [[nil]])
    }

    // MARK: - Launch

    func test_a_running_shell_is_attached_to_not_restored() async {
        // Even with the setting off: turning it off must not strand a shell.
        holders.runningIDs = ["a"]
        var core: MockProjectCoreClient!
        let model = model(live: ["a"]) { core = $0; $0.snapshotsBySessionID["a"] = .fixture(lines: ["old screen"]) }
        await model.load()
        XCTAssertEqual(core.reconciledRunning, [["a"]])
        XCTAssertEqual(hosts.map(\.commands), [["attach a"]])
        // Replaying types `cat <file>` into whatever is running there.
        XCTAssertEqual(hosts.map(\.initialInputs), [[nil]])
        XCTAssertEqual(model.liveSessions.map(\.id), ["a"])
        XCTAssertTrue(core.startedSessions.isEmpty)
    }

    func test_a_running_shell_that_cannot_be_shown_is_not_replaced() async {
        // An ordinary shell under the same id would hide the running one, and
        // closing it would end that one unseen.
        holders.runningIDs = ["a"]
        holders.canStart = false
        let model = model(live: ["a"])
        await model.load()
        XCTAssertTrue(hosts.isEmpty, "\(hosts.map(\.commands))")
        XCTAssertNotNil(model.loadErrorMessage)
        XCTAssertTrue(holders.ended.isEmpty)
    }

    func test_a_holder_that_dies_while_being_attached_to_leaves_its_screen() async {
        holders.runningIDs = ["a"]
        let model = model(live: ["a"]) { $0.snapshotsBySessionID["a"] = .fixture(lines: ["old screen"]) }
        await model.load()
        holders.runningIDs = []
        await model.relayDidEnd(sessionID: "a")   // never said "ready"
        XCTAssertEqual(hosts.count, 2)
        XCTAssertNotNil(hosts[1].initialInputs[0], "빈 셸이 열렸다")
    }

    func test_a_shell_that_died_before_its_project_was_opened_gets_its_screen_back() async {
        holders.runningIDs = ["a"]
        let model = model(live: ["a"]) { $0.snapshotsBySessionID["a"] = .fixture(lines: ["old screen"]) }
        await model.load()
        hosts.removeAll()
        // The same, with the holder gone between the launch and the click.
        holders.runningIDs = ["a"]
        let late = self.model(live: ["a"]) { core in
            core.snapshotsBySessionID["a"] = .fixture(lines: ["old screen"])
            core.onReconcile = { [weak self] in self?.holders.runningIDs = [] }
        }
        await late.load()
        XCTAssertEqual(hosts.map(\.commands), [[nil]])
        XCTAssertNotNil(hosts[0].initialInputs[0], "빈 셸이 열렸다 — 이전 화면을 잃었다")
        XCTAssertEqual(late.liveSessions.map(\.id), ["a"], "같은 행을 그대로 쓴다")
        _ = model
    }

    // MARK: - The relay ends

    private func heldTab() async throws -> (AppModel, String) {
        holders.opensNewTabs = true
        let model = model()
        await model.load()
        await model.newSession()
        let id = try XCTUnwrap(model.liveSessions.first?.id)
        holders.runningIDs = [id]
        return (model, id)
    }

    func test_a_shell_that_exits_closes_its_tab() async throws {
        let (model, id) = try await heldTab()
        holders.say(.ready(42), about: id)
        holders.runningIDs = []
        holders.say(.exited, about: id)
        await model.relayDidEnd(sessionID: id)
        XCTAssertTrue(model.liveSessions.isEmpty)
        XCTAssertEqual(hosts.count, 1)
    }

    func test_the_reason_may_arrive_after_the_relay_is_gone() async throws {
        let (model, id) = try await heldTab()
        holders.say(.ready(42), about: id)
        let settling = Task { await model.relayDidEnd(sessionID: id) }
        await Task.yield()
        holders.say(.exited, about: id)
        await settling.value
        XCTAssertTrue(model.liveSessions.isEmpty, "exit을 친 사용자에게 셸을 다시 열어 줬다")
    }

    func test_losing_only_the_relay_attaches_again() async throws {
        let (model, id) = try await heldTab()
        holders.say(.ready(42), about: id)
        await model.relayDidEnd(sessionID: id)
        XCTAssertEqual(hosts.map(\.commands), [["open \(id)"], ["attach \(id)"]])
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
        XCTAssertTrue(holders.ended.isEmpty)
        XCTAssertTrue(model.hosts[id] === hosts[1], "죽은 표면은 다시 쓸 수 없다")
    }

    func test_a_relay_that_keeps_failing_is_not_restarted_for_ever() async throws {
        let (model, id) = try await heldTab()
        for _ in 0..<10 { await model.relayDidEnd(sessionID: id) }
        XCTAssertEqual(hosts.count, 4, "처음 하나와 세 번의 재시도")
        XCTAssertNotNil(model.loadErrorMessage)
        XCTAssertTrue(holders.ended.isEmpty, "살아 있는 셸을 끝냈다")
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
    }

    func test_a_holder_that_never_started_falls_back_to_an_ordinary_tab() async throws {
        let (model, id) = try await heldTab()
        holders.runningIDs = []
        await model.relayDidEnd(sessionID: id)
        XCTAssertEqual(hosts.map(\.commands), [["open \(id)"], [nil]])
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
        // An ordinary tab from here on: Ghostty closes it, not us.
        XCTAssertFalse(model.isHeld(sessionID: id))
    }

    func test_a_holder_that_dies_brings_the_screen_back_in_a_new_shell() async throws {
        let (model, id) = try await heldTab()
        holders.say(.ready(42), about: id)
        hosts[0].viewport = .fixture(lines: ["last words"])
        holders.runningIDs = []
        holders.say(.lost, about: id)
        await model.relayDidEnd(sessionID: id)
        XCTAssertEqual(hosts.count, 2)
        XCTAssertEqual(hosts[1].commands, ["open \(id)"])
        XCTAssertNotNil(hosts[1].initialInputs[0])
    }

    func test_a_closing_surface_does_not_close_a_held_tab() async throws {
        let (model, id) = try await heldTab()
        model.surfaceAskedToClose(sessionID: id)
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
    }

    // MARK: - Closing and quitting

    func test_closing_a_tab_ends_its_shell_and_quitting_does_not() async throws {
        let (model, id) = try await heldTab()
        model.saveAllSessionsForRestore()
        XCTAssertTrue(holders.ended.isEmpty)
        hosts[0].finishClose(sessionID: id, snapshot: .fixture(lines: []), closeReason: .userClosed)
        XCTAssertEqual(holders.ended, [id])
    }

    func test_closing_a_tab_that_was_never_shown_ends_its_shell() async {
        holders.runningIDs = ["elsewhere"]
        var core: MockProjectCoreClient!
        let model = model { core = $0 }
        await model.load()
        model.closeSession(id: "elsewhere")
        XCTAssertEqual(holders.ended, ["elsewhere"])
        for _ in 0..<100 where core.closedSessionIDs.isEmpty { await Task.yield(); try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(core.closedSessionIDs, ["elsewhere"], "행이 live로 남으면 다음 실행에 탭이 돌아온다")
    }

    func test_quitting_for_good_ends_every_shell_after_saving_its_screen() async throws {
        holders.runningIDs = ["elsewhere"]
        let (model, id) = try await heldTab()
        holders.runningIDs = [id, "elsewhere"]
        hosts[0].viewport = .fixture(lines: ["$ "])
        model.endsSessionsOnQuit = true
        model.prepareToQuit()
        XCTAssertEqual(Set(holders.ended), [id, "elsewhere"])
        XCTAssertEqual(hosts[0].restoreReads, 1)
        // The tabs themselves are not closed: they come back with their screens.
        XCTAssertEqual(model.liveSessions.map(\.id), [id])
    }

    func test_an_ordinary_quit_ends_nothing() async throws {
        let (model, _) = try await heldTab()
        model.prepareToQuit()
        XCTAssertTrue(holders.ended.isEmpty)
    }

    func test_shells_no_tab_belongs_to_are_offered_not_killed() async {
        holders.runningIDs = ["a", "stray"]
        let model = model(live: ["a"])
        await model.load()
        XCTAssertEqual(model.straySessionIDs, ["stray"])
        XCTAssertTrue(holders.ended.isEmpty)
        model.endStraySessions()
        XCTAssertEqual(holders.ended, ["stray"])
        XCTAssertTrue(model.straySessionIDs.isEmpty)
    }

    // MARK: - Projects with both kinds of tab

    func test_interrupted_tabs_come_back_beside_running_ones() async {
        holders.runningIDs = ["a"]
        let model = model(live: ["a"], interrupted: ["b"])
        await model.load()
        XCTAssertEqual(model.liveSessions.count, 2, "산 탭이 있으면 죽은 탭을 복원하지 않았다")
        XCTAssertEqual(hosts.map(\.commands), [["attach a"], [nil]])
    }

    func test_choosing_a_new_terminal_still_silences_the_offer() async {
        // Off or on, held tabs or none: the offer is for a project where the
        // user has not started working yet.
        let model = model()
        await model.load()
        await model.newSession()
        XCTAssertFalse(model.hasOnlyReattachedTabs)
        XCTAssertTrue(self.model().hasOnlyReattachedTabs)
    }

    func test_restoring_twice_at_once_restores_once() async {
        // The second starts while the first is still reading a screen, which is
        // what a second click on Restore does.
        var core: MockProjectCoreClient!
        let model = model(live: ["a"], interrupted: ["b"]) { core = $0 }
        holders.runningIDs = ["a"]
        var again: Task<Void, Never>?
        core.onLatestSnapshot = { [weak model] in
            guard again == nil else { return }
            again = Task { await model?.restoreInterruptedTabs(projectID: "p") }
            for _ in 0..<20 { await Task.yield() }
        }
        await model.load()
        await again?.value
        XCTAssertNotNil(again)
        XCTAssertEqual(core.startedSessions.count, 1)
    }

    // MARK: - Is it busy?

    func test_a_held_tab_is_judged_by_its_shell_not_by_the_relay() async throws {
        let (model, id) = try await heldTab()
        XCTAssertNil(model.shellPID(of: id))
        holders.say(.ready(42), about: id)
        XCTAssertEqual(model.shellPID(of: id), 42)
    }
}
