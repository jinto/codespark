import AppKit
import Combine
import Foundation
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    @Published var projects: [ProjectSummaryViewData] = []
    /// The project on screen, as one value — see `Selection`. It replaced a
    /// pair (`selectedProjectID`, `selectedProject`) that could name two
    /// different projects at once, and did, for the length of every lookup.
    @Published var selection: Selection = .none
    @Published var activeSessionID: String? {
        didSet {
            guard let id = activeSessionID else { return }
            // A tab carries its worktree, so selecting one moves the sidebar with
            // it rather than recording the choice against whatever was active.
            let owner = liveSessions.first { $0.id == id }?.workspacePath
            // A worktree that no longer exists is not somewhere to move the
            // sidebar to — such a tab is regrouped under main and stays put.
            let ownerIsReal = workspaces.isEmpty || workspaces.contains { $0.path == owner }
            guard let path = (owner?.isEmpty == false && ownerIsReal) ? owner : activeWorkspacePath
            else { return }
            // Record before switching: `activeWorkspacePath`'s observer reads this
            // map, and the inequality guard is what stops the two from recursing.
            workspaceSelectedSessions[path] = id
            if activeWorkspacePath != path { activeWorkspacePath = path }
        }
    }
    @Published var liveSessions: [SessionViewData] = []

    /// Nil when there can be none: tests, or a home folder too deep for a socket.
    let sessionHolders: (any SessionHolding)?
    /// The same for shells on servers.
    let remoteSessions: (any RemoteSessionHolding)?
    /// Shells still running that no tab belongs to — a crash between closing a
    /// tab and ending its shell. The user decides; something may be running there.
    @Published var straySessionIDs: Set<String> = []
    /// A server's name and what was found there, while the user decides about it.
    struct RemoteQuestion {
        let server: String
        let probe: RemoteHolder.Probe
        fileprivate let answer: CheckedContinuation<Bool?, Never>
    }
    @Published private(set) var remoteQuestion: RemoteQuestion?
    @Published private(set) var remoteActivity: String?
    /// Tabs whose surface only relays to a holder.
    private var heldTabs: [String: HeldTab] = [:]
    /// Tabs whose surface relays to a holder on a server.
    private var remoteTabs: Set<String> = []
    /// Rows that were left live at launch because their shells were running.
    private var reattachedIDs: Set<String> = []
    private var relayFailures: [String: [Date]] = [:]
    /// How long to wait for a holder to say why its relay ended.
    var relayGrace: TimeInterval = 1

    private struct HeldTab {
        /// Its shell was running before this surface: there is a screen to lose.
        let isReattached: Bool
        let stopWatching: () -> Void
        private(set) var shellPID: pid_t?
        /// `.exited` or `.lost`, once either has been heard.
        private(set) var hasEnded: SessionEvent?
        init(isReattached: Bool, stopWatching: @escaping () -> Void) {
            self.isReattached = isReattached
            self.stopWatching = stopWatching
        }
        mutating func hear(_ event: SessionEvent) {
            if case .ready(let pid) = event { shellPID = pid } else { hasEnded = event }
        }
    }

    /// All sessions across all projects — keeps Ghostty surfaces alive during project switches
    @Published private(set) var allSessions: [SessionViewData] = []
    @Published var loadErrorMessage: String?
    /// The existing project a create was refused for — the folder is already open.
    @Published var duplicateProjectName: String?
    @Published var sessionStates: [String: TerminalState] = [:]
    var debounceTasks: [String: Task<Void, Never>] = [:]
    /// The screen each tab's last stored checkpoint saw, so an unchanged tab isn't re-read.
    var checkpointedScreens: [String: [String]] = [:]
    /// Tabs whose program asked for an answer (OSC 9/777) nobody has typed yet.
    var sessionsAwaitingAnswer: Set<String> = []
    @Published var pendingCloseSessionID: String?
    @Published var gitBranches: [String: String] = [:]
    /// Project folders git has been asked about and disowned. Kept apart from
    /// "not asked yet": both have no branch, but only one of them knows it.
    @Published var nonGitProjectPaths: Set<String> = []
    @Published var workspaces: [WorkspaceViewData] = []
    @Published private(set) var expandedProjectIDs: Set<String> = AppModel.savedExpandedProjectIDs()
    @Published private(set) var projectGroups = ProjectGroups() {
        didSet {
            guard projectGroups != oldValue else { return }
            defaults.set(try? JSONEncoder().encode(projectGroups), forKey: StorageKeys.projectGroups)
        }
    }
    /// Groups whose shelf is open (`""` = the default group). In memory only, so
    /// every launch starts with the shelves shut.
    @Published private(set) var openShelves: Set<String> = []
    /// Set by the `Cmd` digits only. A click aims at a row already on screen;
    /// a digit is pressed blind, and the row it lands in may be scrolled away.
    @Published private(set) var sidebarScrollRequest: SidebarPresenter.ScrollRequest?
    @Published private(set) var resumableAgentSessions: [ResumableAgentSession] = []
    @Published var activeWorkspacePath: String? {
        didSet {
            guard let path = activeWorkspacePath else { return }
            // The project remembers where you were, so coming back to it does not
            // drop you at the repo root.
            if let projectID = selection.id { projectSelectedWorkspaces[projectID] = path }
            selectRememberedSession(in: path)
        }
    }

    /// Picks the tab this workspace was last on, falling back to its first.
    private func selectRememberedSession(in path: String) {
        // `workspaces` is empty until a project is applied — fall back to the
        // flat list then, so an early selection isn't thrown away.
        var scoped: [String] = []
        if workspaces.isEmpty {
            scoped = liveSessions.map(\.id)
        } else if let workspace = workspaces.first(where: { $0.path == path }) {
            scoped = workspace.sessions.map(\.id)
        }

        if let savedID = workspaceSelectedSessions[path], scoped.contains(savedID) {
            activeSessionID = savedID
        } else if let first = scoped.first {
            activeSessionID = first
            workspaceSelectedSessions[path] = first
        } else {
            // Nothing open here, so nothing may stay selected — the tab bar
            // is empty and the active tab must not point outside it.
            activeSessionID = nil
        }
    }

    /// Tabs belong to the worktree they were opened in, so the tab bar shows only
    /// the active worktree's. Falls back to every tab before workspaces exist.
    var visibleSessions: [SessionViewData] {
        guard !workspaces.isEmpty, let path = activeWorkspacePath else { return liveSessions }
        guard let workspace = workspaces.first(where: { $0.path == path }) else { return [] }
        let ids = Set(workspace.sessions.map(\.id))
        return liveSessions.filter { ids.contains($0.id) }
    }
    var workspaceSelectedSessions: [String: String] = [:]  // workspacePath → sessionID
    var projectSelectedWorkspaces: [String: String] = [:]  // projectID → workspacePath
    @Published var pendingSSHReconnectProjectID: String?
    @Published var pendingWorkspaceRecoveryProjectID: String?
    /// One sheet for a new project, wherever it lives. It used to be two flags
    /// and two menu items, which made "which kind of project is this" the first
    /// question rather than a detail of the answer.
    @Published var showNewProjectSheet = false
    /// One flag rather than view state, so the sidebar's context menu and the
    /// tab bar's button open the same sheet over the main area.
    @Published var showNewWorktreeSheet = false

    /// How far a restore has got. Each tab costs a round trip, and an ssh tab
    /// waits on a remote host after that, so the wait is long enough to need
    /// saying out loud. nil whenever nothing is being restored.
    struct RestoreProgress: Equatable {
        /// Whose restore this is. A restore outlives the screen that started it —
        /// switch projects halfway and the count would otherwise follow you and
        /// promise tabs that are landing somewhere else.
        var projectID: String
        var completed: Int
        var total: Int

        var fraction: Double { total > 0 ? Double(completed) / Double(total) : 0 }
    }
    @Published private(set) var restoreProgress: RestoreProgress?

    /// The worktree you stood on was deleted behind the app's back, and its tabs
    /// were taken in elsewhere. Said once, until dismissed.
    struct WorktreeRemovedNotice: Equatable {
        var projectID: String
        var branch: String
        var movedTabs: Int
        var into: String
    }
    @Published private(set) var worktreeRemovedNotice: WorktreeRemovedNotice?

    /// The notice belongs to the project it happened in, like a restore's count.
    var worktreeRemovedNoticeOnScreen: WorktreeRemovedNotice? {
        guard let worktreeRemovedNotice, worktreeRemovedNotice.projectID == selection.id else { return nil }
        return worktreeRemovedNotice
    }

    func dismissWorktreeRemovedNotice() { worktreeRemovedNotice = nil }

    /// The restore the project on screen is waiting for, if it is waiting for one.
    private var progressForSelectedProject: RestoreProgress? {
        guard let restoreProgress, restoreProgress.projectID == selection.id else { return nil }
        return restoreProgress
    }

    /// What the main area shows. Kept here as one decision so the view does not
    /// restate it in a chain of conditions only a running app can check.
    enum MainAreaContent: Equatable {
        case sshReconnect
        case restoring(RestoreProgress)
        case empty
        case terminals
    }

    var mainAreaContent: MainAreaContent {
        // Whose offer it is, not merely that there is one. Left unasked, the
        // reconnect screen followed you onto the next project and sat there for
        // its whole lookup, with its button wired to the host you had left.
        // `progressForSelectedProject` asks; this did not.
        if pendingSSHReconnectProjectID != nil,
           pendingSSHReconnectProjectID == selection.id,
           liveSessions.isEmpty { return .sshReconnect }
        // A tab that is already back gets the room. Restoring the rest is said in
        // a strip above it, not by covering the terminal the user can use now.
        guard visibleSessions.isEmpty else { return .terminals }
        if let progress = progressForSelectedProject { return .restoring(progress) }
        return .empty
    }

    /// The strip above a terminal, for the tabs still on their way back.
    var restoreBannerProgress: RestoreProgress? {
        mainAreaContent == .terminals ? progressForSelectedProject : nil
    }

    let core: ProjectCoreClientProtocol
    private let terminalFactory: (SessionViewData) -> any TerminalHostProtocol
    private(set) var hosts: [String: any TerminalHostProtocol] = [:]
    private var detailTask: Task<Void, Never>?
    /// Which navigation is the current one. Every `selectProject` takes the next
    /// number, and anything a navigation does *after* its round trip has to ask
    /// whether it still holds it.
    ///
    /// Cancelling the detail task covers the work inside the task — every branch
    /// there checks. It does not cover the statement a caller left after its own
    /// `await`, and `selectWorktree` had one: a digit overtaken by the next digit
    /// went on to write its worktree path into whichever project had landed
    /// meanwhile. Nothing there matches that path, so the tab bar empties and the
    /// main area offers "New Terminal" over a running tab.
    private var navigation = 0
    var idleTimer: AnyCancellable?
    var checkpointTimer: AnyCancellable?
    var activationObserver: AnyCancellable?
    private var hasReconciledOnLaunch = false
    let gitBranchService = GitBranchService()
    let gitWorktreeService = GitWorktreeService()

    /// Where the project order and groups are kept. Injected because the test
    /// host shares `.standard` with the real app.
    private let defaults: UserDefaults

    init(
        core: ProjectCoreClientProtocol,
        terminalFactory: @escaping (SessionViewData) -> any TerminalHostProtocol = { _ in NoOpTerminalHost() },
        defaults: UserDefaults = .standard,
        sessionHolders: (any SessionHolding)? = nil,
        remoteSessions: (any RemoteSessionHolding)? = nil
    ) {
        self.core = core
        self.sessionHolders = sessionHolders
        self.remoteSessions = remoteSessions
        self.terminalFactory = terminalFactory
        self.defaults = defaults
        if let data = defaults.data(forKey: StorageKeys.projectGroups),
           let saved = try? JSONDecoder().decode(ProjectGroups.self, from: data) {
            projectGroups = saved
        }
        startMonitorTimers()
        remoteSessions?.shellsRemoved = { [weak self] ids in
            for id in ids {
                self?.terminalHostDidClose(sessionID: id, snapshot: TerminalSnapshotViewData(cols: 0, rows: 0, lines: []), closeReason: .userClosed)
            }
        }
    }

    func attachLiveSessions() async {
        guard let project = selection.detail else { return }
        // SSH projects: reattach existing sessions if any, otherwise show reconnect prompt
        if project.transport == "ssh" {
            let kept = remoteSessions?.running() ?? []
            for session in project.liveSessions where hosts[session.id] == nil && kept.contains(session.id) {
                // Shown only if the server turns out not to have the shell any more.
                let screen = (try? await core.latestSnapshot(sessionID: session.id)) ?? nil
                guard !Task.isCancelled else { return }
                guard hosts[session.id] == nil else { continue }
                if !allSessions.contains(where: { $0.id == session.id }) {
                    allSessions.append(session)
                }
                reattachRemotely(session, replaying: screen)
            }
            let existingSSH = project.liveSessions.filter { hosts[$0.id] != nil }
            if !existingSSH.isEmpty {
                liveSessions = existingSSH
                activeSessionID = rememberedSession() ?? existingSSH.first?.id
            } else {
                liveSessions = []
                activeSessionID = nil
            }
            return
        }
        liveSessions = project.liveSessions
        for session in liveSessions where hosts[session.id] == nil {
            // Its shell was running at launch and has gone since: bring back what
            // was on its screen, not an empty prompt.
            var replay: String?
            if reattachedIDs.contains(session.id), sessionHolders?.isRunning(session.id) == false {
                replay = ((try? await core.latestSnapshot(sessionID: session.id)) ?? nil)
                    .flatMap { RestoredScreenReplay.prepare(snapshot: $0) }
                guard hosts[session.id] == nil else { continue }
            }
            if !allSessions.contains(where: { $0.id == session.id }) {
                allSessions.append(session)
            }
            openHost(for: session, initialInput: replay)
        }
        // Reopening a project must not throw away which tab its active worktree
        // was on — the first one is only the fallback.
        activeSessionID = rememberedSession() ?? visibleSessions.first?.id
        syncProjectSessionDetails()
    }

    // MARK: - Tabs whose shells live outside the app

    /// Gives a tab its terminal. The one place that decides whether the shell is
    /// the surface's own or a holder's.
    private func openHost(
        for session: SessionViewData,
        command: String? = nil,
        initialInput: String? = nil,
        sshInfo: SSHConnectionInfo? = nil,
        mayHold: Bool = true,
        isRemote: Bool = false
    ) {
        var command = command
        var initialInput = initialInput
        let id = session.id
        heldTabs.removeValue(forKey: id)?.stopWatching()
        if isRemote { remoteTabs.insert(id) } else { remoteTabs.remove(id) }
        if mayHold, command == nil, let sessionHolders {
            let isRunning = sessionHolders.isRunning(id)
            let relay = isRunning || sessionHolders.opensNewTabs
                ? sessionHolders.command(for: id, attachOnly: isRunning) : nil
            if isRunning, relay == nil {
                // An ordinary shell here would pass for the one that is running,
                // and closing it would end that one unseen.
                loadErrorMessage = "“\(session.title)” is still running, but CodeSpark could not set up what it needs to show it. Free some disk space or reinstall, then restart CodeSpark."
                return
            }
            if let relay {
                command = relay
                // Input goes to whatever is running, which is no longer a prompt.
                if isRunning { initialInput = nil }
                heldTabs[id] = HeldTab(isReattached: isRunning, stopWatching: sessionHolders.watch(id) { [weak self] event in
                    self?.heldTabs[id]?.hear(event)
                })
            }
        }
        var host = terminalFactory(session)
        host.delegate = self
        #if GHOSTTY_FIRST
        if let sshInfo, let ghosttyHost = host as? GhosttyTerminalHost {
            ghosttyHost.sshConnectionInfo = sshInfo
        }
        #endif
        host.attach(sessionID: id, command: command, initialInput: initialInput)
        hosts[id] = host
    }

    /// A tab whose shell is on a server and should still be running there.
    private func reattachRemotely(_ session: SessionViewData, replaying screen: TerminalSnapshotViewData?) {
        guard let (command, info) = remoteSessions?.reattach(session.id, in: session.lastCwd, replaying: screen) else {
            loadErrorMessage = "“\(session.title)” is still running on its server, but CodeSpark could not set up what it needs to show it. Free some disk space or reinstall, then restart CodeSpark."
            return
        }
        openHost(for: session, command: command, sshInfo: info, mayHold: false, isRemote: true)
    }

    /// The same as `relayDidEnd` for a shell on a server. The relay itself connects
    /// again and says what went wrong, so it only ends when there is nothing left
    /// to show — or when it was killed.
    private func remoteRelayDidEnd(sessionID id: String, as ending: RemoteEnding?) {
        guard let ended = hosts[id], let session = allSessions.first(where: { $0.id == id }) else { return }
        guard ending == nil else {
            terminalHostDidClose(
                sessionID: id,
                snapshot: ended.extractSnapshot() ?? TerminalSnapshotViewData(cols: 0, rows: 0, lines: []),
                closeReason: .processExited
            )
            return
        }
        let recent = (relayFailures[id] ?? []).filter { $0.timeIntervalSinceNow > -60 }
        relayFailures[id] = recent + [Date()]
        guard recent.count < 3 else {
            loadErrorMessage = "“\(session.title)” is still running on its server, but its screen can't be reached. Restart CodeSpark to try again."
            return
        }
        reattachRemotely(session, replaying: ended.extractRestoreSnapshot())
        objectWillChange.send()
    }

    /// Whether the exit of the process on a tab's surface is ours to deal with.
    /// False leaves Ghostty to say "Process exited", which is where an ordinary
    /// ssh tab shows why it ended.
    func surfaceProcessDidExit(sessionID id: String) -> Bool {
        // Quit and End All: these tabs come back with their screens.
        if endsSessionsOnQuit, isHeld(sessionID: id) { return true }
        if remoteTabs.contains(id) {
            let ending = remoteSessions?.takeEnding(of: id)
            if ending == .plain { remoteTabs.remove(id); return false }
            // Not from inside Ghostty's callback: this may free the surface.
            Task { remoteRelayDidEnd(sessionID: id, as: ending) }
            return true
        }
        guard heldTabs[id] != nil else { return false }
        Task { await relayDidEnd(sessionID: id) }
        return true
    }

    /// The process a held tab's surface was running is gone. Why decides what the
    /// tab does next, and only the holder knows: Ghostty's exit code is not to be
    /// trusted on macOS, and it is the relay's anyway.
    func relayDidEnd(sessionID id: String) async {
        guard let ended = hosts[id], heldTabs[id] != nil else { return }
        // The holder says why before it hangs up, but on another connection.
        let deadline = Date().addingTimeInterval(relayGrace)
        while heldTabs[id]?.hasEnded == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        // Closed, or reopened, while we waited.
        guard hosts[id] === ended, let tab = heldTabs[id],
              let session = allSessions.first(where: { $0.id == id }) else { return }

        if tab.hasEnded == .exited {
            terminalHostDidClose(
                sessionID: id,
                snapshot: ended.extractSnapshot() ?? TerminalSnapshotViewData(cols: 0, rows: 0, lines: []),
                closeReason: .processExited
            )
            return
        }
        let recent = (relayFailures[id] ?? []).filter { $0.timeIntervalSinceNow > -60 }
        relayFailures[id] = recent + [Date()]
        if sessionHolders?.isRunning(id) == true {
            // The shell is fine. A dead surface closes at the next key, so it
            // gets a new one rather than a second life.
            guard recent.count < 3 else {
                loadErrorMessage = "“\(session.title)” is still running, but its screen can't be reached. Restart CodeSpark to try again."
                return
            }
            openHost(for: session)
        } else {
            // Gone. What was on screen is in this surface if the shell ever got
            // to it, and otherwise where the last run saved it.
            var screen: TerminalSnapshotViewData?
            if tab.shellPID != nil {
                screen = ended.extractRestoreSnapshot()
            } else if tab.isReattached {
                screen = (try? await core.latestSnapshot(sessionID: id)) ?? nil
                guard hosts[id] === ended else { return }
            }
            // A new tab that never answered can't be held here; another try would
            // fail the same way in front of the user.
            openHost(for: session, initialInput: screen.flatMap { RestoredScreenReplay.prepare(snapshot: $0) },
                     mayHold: (tab.shellPID != nil || tab.isReattached) && recent.count < 3)
        }
        // `hosts` isn't published, and the view on screen is the dead one.
        objectWillChange.send()
    }

    /// Set by "Quit and End All Sessions", acted on once the screens are saved.
    var endsSessionsOnQuit = false

    /// The last word before the app goes. The tabs stay open in the store either
    /// way: the next launch attaches to a shell or brings back its screen.
    func prepareToQuit() {
        saveAllSessionsForRestore()
        sessionHolders?.finish(endingAll: endsSessionsOnQuit)
        remoteSessions?.finish(endingAll: endsSessionsOnQuit)
    }

    func endStraySessions() {
        straySessionIDs.forEach { sessionHolders?.end($0); remoteSessions?.end($0) }
        straySessionIDs = []
    }

    func isHeld(sessionID: String) -> Bool { heldTabs[sessionID] != nil || remoteTabs.contains(sessionID) }

    /// The shell to judge a tab by. A held tab's surface runs only the relay,
    /// which never has children and would read as idle for good.
    func shellPID(of sessionID: String) -> pid_t? {
        if let tab = heldTabs[sessionID] { return tab.shellPID }
        if remoteTabs.contains(sessionID) { return nil }   // it always has a child: ssh
        return hosts[sessionID]?.shellPID
    }

    /// Nothing here was opened by the user in this run: every tab is one we
    /// attached to again. An offer to restore the rest still makes sense then,
    /// and stops making sense the moment they open a terminal of their own.
    var hasOnlyReattachedTabs: Bool { liveSessions.allSatisfy { reattachedIDs.contains($0.id) } }

    /// The tab the active workspace was last on, if it is still open here.
    private func rememberedSession() -> String? {
        guard let path = activeWorkspacePath,
              let saved = workspaceSelectedSessions[path],
              visibleSessions.contains(where: { $0.id == saved }) else { return nil }
        return saved
    }

    func load() async {
        do {
            if !hasReconciledOnLaunch {
                let over = remoteSessions?.settleLastRun() ?? []
                reattachedIDs = (sessionHolders?.running() ?? []).union(remoteSessions?.running() ?? [])
                try await core.reconcileInterruptedSessions(running: reattachedIDs)
                for id in over where (try? await core.consumeInterruptedSession(sessionId: id)) != nil { remoteSessions?.rowIsClosed(id) }
                remoteSessions?.deliverEnds()
                hasReconciledOnLaunch = true
            }
            let projects = try await core.listProjectSummaries()
            straySessionIDs = (sessionHolders?.running() ?? []).union(remoteSessions?.running() ?? [])
                .subtracting(projects.flatMap { $0.liveSessionDetails.map(\.id) })
            self.projects = applySavedProjectOrder(to: projects)
            persistProjectOrder()

            guard !projects.isEmpty else {
                cancelInflightWork()
                selection = .none
                clearDetailState()
                loadErrorMessage = nil
                return
            }

            let resolvedProjectID = if let chosen = selection.id,
                                       projects.contains(where: { $0.id == chosen }) {
                chosen
            } else {
                projects[0].id
            }

            await selectProject(id: resolvedProjectID)
            await restoreInterruptedTabs(projectID: resolvedProjectID)
        } catch {
            cancelInflightWork()
            projects = []
            selection = .none
            clearDetailState()
            loadErrorMessage = error.localizedDescription
        }
    }

    /// Returns whether this navigation was still the current one when it
    /// finished — false once a later one overtook it, which is the answer a
    /// caller needs before acting on the project it asked for.
    ///
    /// `landingOn` is the worktree the project should *open* in, for a caller
    /// that already knows — a digit names one. Without it the project opens
    /// where it was last left and the caller moves it afterwards, which is a
    /// step you can watch happen.
    @discardableResult
    func selectProject(
        id: String?,
        promptForRecovery: Bool = false,
        landingOn landingWorkspacePath: String? = nil
    ) async -> Bool {
        cancelInflightWork()
        navigation += 1
        let generation = navigation
        let choices = worktreeChoices
        pendingWorkspaceRecoveryProjectID = nil

        guard let id else {
            selection = .none
            clearDetailState()
            loadErrorMessage = nil
            return navigation == generation
        }

        // Picked now; its detail lands below. The project being left stays on
        // screen meanwhile — the pane must not blink empty for a round trip —
        // and `Selection` is what keeps that borrowed detail out of reach of
        // everything acting for the new one.
        //
        // Unless the project on screen *is* the one being asked about, which a
        // row click always is: clicking a row is how its tree toggles, so the
        // project you are standing in is reselected constantly. The detail on
        // screen is genuinely its own, so it stays landed and the worktree
        // under the tab bar goes on counting while the refresh runs.
        if let onScreen = selection.onScreen, onScreen.id == id {
            selection = .loaded(onScreen)
        } else {
            selection = .pending(id: id, onScreen: selection.onScreen)
        }

        let task = Task {
            do {
                let detail = try await core.projectDetail(id: id)
                guard !Task.isCancelled else { return }
                apply(detail: detail, landingOn: landingWorkspacePath, unlessPickedSince: choices)
                // Before the tabs open: what goes wrong with one of them must stay up.
                loadErrorMessage = nil
                await attachLiveSessions()
                // SSH projects: show reconnect prompt if no live sessions
                if detail.transport == "ssh" && liveSessions.isEmpty {
                    pendingSSHReconnectProjectID = id
                } else {
                    pendingSSHReconnectProjectID = nil
                }
                // Two gates guard remote scanning — this one and the filter in
                // `worktreeProjectPaths`. Ask the same question in both places
                // so opening one without the other cannot happen.
                if worktreeProjectPaths.contains(detail.path) {
                    gitWorktreeService.expireCache(for: detail.path)
                    await gitWorktreeService.refreshWorktrees(for: worktreeProjectPaths)
                    // The longest wait in here, and an impatient second click
                    // cancels this one halfway through it. Everything below
                    // speaks for a project that is no longer the one on screen.
                    guard !Task.isCancelled else { return }
                    recomputeWorkspaces()
                }
                refreshAgentSessions()
                if promptForRecovery,
                   hasOnlyReattachedTabs,
                   !detail.interruptedSessions.isEmpty {
                    pendingWorkspaceRecoveryProjectID = id
                }
            } catch {
                guard !Task.isCancelled else { return }
                clearDetailState()
                loadErrorMessage = error.localizedDescription
            }
        }
        detailTask = task
        await task.value
        return navigation == generation
    }

    /// Counts the worktrees picked by hand (digit, row, cycle). A navigation in
    /// flight lands on its own worktree only if none was picked since it
    /// started — otherwise its landing, arriving after its round trip, takes
    /// the later pick back: `Cmd+3`, `Cmd+4` into one project landed on 4, then
    /// jumped to 3. Kept apart from `navigation` on purpose: a pick inside the
    /// project does not overtake the project, and callers act on that answer
    /// (a confirmed worktree removal, the New Worktree sheet).
    private(set) var worktreeChoices = 0

    func noteWorktreeChoice() {
        worktreeChoices += 1
    }

    private func cancelInflightWork() {
        detailTask?.cancel()
    }

    private func apply(
        detail: ProjectDetailViewData,
        landingOn requested: String? = nil,
        unlessPickedSince choices: Int
    ) {
        selection = .loaded(detail)
        liveSessions = detail.liveSessions
        // Said once, where it happened: coming back later is not news.
        if worktreeRemovedNotice?.projectID != detail.id { worktreeRemovedNotice = nil }
        // The selection still names the *previous* project's worktree. Let it go
        // before recomputing, or the missing-worktree guard below reads it as a
        // worktree that vanished and overwrites what this project remembers.
        activeWorkspacePath = nil
        recomputeWorkspaces()
        // Reopening a project lands on the worktree it was left in — its path is
        // only the starting point, and the fallback when that worktree is gone.
        // The observer then picks that worktree's tab. Setting the tab first
        // would leave the selection outside the active worktree.
        //
        // Unless the caller named where it is going. `Cmd+4` means a worktree,
        // not a project, and opening at the remembered one first is a step the
        // user watches: the row they left highlights, sits there for the length
        // of the worktree refresh, and only then does the one they asked for.
        // And unless a worktree was picked by hand meanwhile — only possible
        // when reselecting the project on screen, whose detail stays landed —
        // and the memory below already holds that pick.
        let landing = (worktreeChoices == choices ? requested : nil) ?? projectSelectedWorkspaces[detail.id]
        activeWorkspacePath = workspaces.contains { $0.path == landing } ? landing : detail.path
    }

    func recomputeWorkspaces() {
        // The project `liveSessions` belongs to, which during a switch is still
        // the one being left — grouping those tabs under the incoming project
        // would put them in a repo that never opened them.
        guard let project = selection.onScreen else {
            workspaces = []
            return
        }
        let sessions = liveSessions.map { s in
            SessionSummary(id: s.id, title: s.title, targetLabel: s.targetLabel, lastCwd: s.lastCwd, workspacePath: s.workspacePath)
        }
        let worktrees = gitWorktreeService.worktrees(for: project.path)
        let previous = workspaces
        workspaces = WorkspaceViewData.groupSessions(sessions, into: worktrees, projectPath: project.path)

        // A worktree can go out from under the selection — removed here, or
        // deleted behind the app's back. Standing on one that no longer exists
        // matches no workspace, so `visibleSessions` empties and the main area
        // goes blank while sibling worktrees still have tabs running.
        //
        // Only when git actually named the worktrees: an empty answer means the
        // lookup failed or has not landed yet, which is no reason to move
        // someone off the worktree they are working in.
        if worktrees?.isEmpty == false, let active = activeWorkspacePath.map(WorkspaceAddress.init),
           !workspaces.contains(where: { WorkspaceAddress($0.path) == active }) {
            let home = WorkspaceAddress(project.path)
            // Deleted from inside its own tab (`git worktree remove .`), the
            // worktree's tabs are regrouped elsewhere. Land where the tab being
            // typed in went, and keep it in front: landing on that workspace's
            // remembered tab instead hides this one and the keyboard with it.
            var kept: WorkspaceViewData?
            if let id = activeSessionID, !closingSessionIDs.contains(id),
               let holder = workspaces.first(where: { $0.sessions.contains { $0.id == id } }) {
                kept = holder
                workspaceSelectedSessions[holder.path] = id
                if let gone = previous.first(where: { WorkspaceAddress($0.path) == active }) {
                    worktreeRemovedNotice = WorktreeRemovedNotice(
                        projectID: project.id, branch: gone.branch,
                        movedTabs: gone.sessions.filter { !closingSessionIDs.contains($0.id) }.count,
                        into: holder.branch)
                }
            }
            activeWorkspacePath = kept?.path
                ?? workspaces.first { WorkspaceAddress($0.path) == home }?.path
                ?? workspaces[0].path
        }
    }

    // MARK: - Project lifecycle

    func createProjectFromFolder() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder to add as a project"
        panel.prompt = "Add"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        let name = url.lastPathComponent
        await createProject(name: name, path: path)
    }

    func createProject(name: String, path: String = "", transport: String = "local") async {
        if refusesDuplicate(path) { return }
        do {
            let newID = try await core.createProject(name: name, path: path, transport: transport)
            let newProject = ProjectSummaryViewData(
                id: newID,
                name: name,
                path: path,
                transport: transport,
                liveSessions: 0,
                recentlyClosedSessions: 0,
                hasInterruptedSessions: false,
                liveSessionDetails: []
            )
            projects.insert(newProject, at: 0)
            persistProjectOrder()
            await selectProject(id: newID)
            await newSession()
        } catch {
            loadErrorMessage = error.localizedDescription
        }
    }

    func renameProject(id: String, newName: String) async {
        if let index = projects.firstIndex(where: { $0.id == id }) {
            projects[index].name = newName
        }
        selection.updateDetail(id: id) {
            ProjectDetailViewData(id: $0.id, name: newName, path: $0.path, transport: $0.transport, liveSessions: $0.liveSessions)
        }
        do {
            try await core.renameProject(id: id, newName: newName)
        } catch {
            NSLog("[CodeSpark] rename failed: \(error)")
        }
    }

    /// One folder, one project: a second row would split its tabs between two
    /// projects. Compared as addresses, so `/tmp/x` and `/private/tmp/x` agree.
    /// Remote spellings are compared as written — `~/x` and `/home/me/x` are
    /// the same folder only the remote host can tell.
    private func refusesDuplicate(_ path: String, excluding id: String? = nil) -> Bool {
        guard !path.isEmpty, let existing = projects.first(where: {
            $0.id != id && !$0.path.isEmpty && WorkspaceAddress($0.path) == WorkspaceAddress(path)
        }) else { return false }
        duplicateProjectName = existing.name
        return true
    }

    func updateProjectPath(id: String, newPath: String) async {
        if refusesDuplicate(newPath, excluding: id) { return }
        if let index = projects.firstIndex(where: { $0.id == id }) {
            projects[index].path = newPath
        }
        selection.updateDetail(id: id) {
            ProjectDetailViewData(id: $0.id, name: $0.name, path: newPath, transport: $0.transport, liveSessions: $0.liveSessions)
        }
        do {
            try await core.updateProjectPath(id: id, newPath: newPath)
        } catch {
            NSLog("[CodeSpark] update path failed: \(error)")
        }
    }

    /// Returns the adjacent project ID (next preferred, then previous).
    private func adjacentProjectID(excluding id: String) -> String? {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return projects.first?.id }
        if index + 1 < projects.count { return projects[index + 1].id }
        if index > 0 { return projects[index - 1].id }
        return nil
    }

    /// Close all live sessions for a project and switch away if it was selected.
    /// Returns the adjacent project ID for selection after removal.
    private func teardownProject(id: String) async -> String? {
        // Ask the store whose tabs they are. `liveSessions` belongs to the project
        // on screen, which on the way from one to another is not the selected one —
        // and closing somebody else's tab ends whatever was running in it.
        let known = projects.first(where: { $0.id == id })?.liveSessionDetails.map(\.id) ?? []
        let sessionIDs = (try? await core.projectDetail(id: id))?.liveSessions.map(\.id) ?? known
        let nextID = adjacentProjectID(excluding: id)
        for sessionID in sessionIDs {
            closeSession(id: sessionID)
        }
        projects.removeAll(where: { $0.id == id })
        return nextID
    }

    /// Cmd+W closes a tab and nothing larger. With no tab on screen it used to
    /// offer to close the whole project — every worktree's tabs one misplaced
    /// keypress away.
    func requestCloseFromShortcut() {
        guard let id = activeSessionID else { return }
        pendingCloseSessionID = id
    }

    func deleteProject(id: String) async {
        let nextID = await teardownProject(id: id)
        removeProjectFromSavedOrder(id: id)
        projectGroups.file(id, in: nil)
        projectGroups.shelved.remove(id)

        var deleteError: String?
        do {
            try await core.deleteProject(id: id)
        } catch {
            deleteError = error.localizedDescription
        }

        if selection.id == id {
            await selectProject(id: nextID)
        }

        if let deleteError {
            loadErrorMessage = deleteError
        }
    }

    // MARK: - Session lifecycle

    /// Off the main actor, because finding these means walking
    /// `~/.codex/sessions` and opening every rollout file in it — and this runs
    /// on every project switch. For anyone with a long Codex history that was a
    /// filesystem walk the UI waited on.
    func refreshAgentSessions() {
        let paths = Set(
            [selection.onScreen?.path, activeWorkspacePath]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                + workspaces.map(\.path)
        )
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                AgentSessionDiscovery.discover(for: Array(paths))
            }.value
            self?.resumableAgentSessions = found
        }
    }

    /// Presents the same session chooser used when opening an interrupted workspace.
    func presentSessionChooser() {
        guard let projectID = selection.id else { return }
        pendingWorkspaceRecoveryProjectID = projectID
    }

    /// The single project order shared by the sidebar and Cmd+1…9 shortcuts.
    var orderedProjects: [ProjectSummaryViewData] {
        projects
    }

    /// A drop says where, and where says which group: above a row is that row's
    /// group, a header is its group, and the space under the list belongs to
    /// the default group, which draws last.
    func moveProject(id: String, to target: ProjectDropTarget) {
        guard let sourceIndex = projects.firstIndex(where: { $0.id == id }) else { return }

        let insertionIndex: Int
        switch target {
        case .before(let targetID):
            guard id != targetID,
                  let targetIndex = projects.firstIndex(where: { $0.id == targetID }) else { return }
            // The row it lands above shifts up once the dragged one is lifted out.
            insertionIndex = targetIndex > sourceIndex ? targetIndex - 1 : targetIndex
            projectGroups.file(id, in: projectGroups.groupID(of: targetID))
            // Shelves are drawn apart from the rows, so a project keeping its
            // own shelving would land somewhere other than where it was dropped.
            if projectGroups.shelved.contains(targetID) {
                projectGroups.shelved.insert(id)
            } else {
                projectGroups.shelved.remove(id)
            }
        case .end:
            insertionIndex = projects.count - 1
            projectGroups.file(id, in: nil)
        case .group(let groupID):
            // Last in the one order is last in its group.
            insertionIndex = projects.count - 1
            projectGroups.file(id, in: groupID)
        }

        let project = projects.remove(at: sourceIndex)
        projects.insert(project, at: insertionIndex)
        persistProjectOrder()
    }

    // MARK: - Project groups

    @discardableResult
    func createGroup(named name: String, with projectID: String) -> String {
        let id = UUID().uuidString
        projectGroups.groups.append(ProjectGroups.Group(id: id, name: name))
        moveProject(id: projectID, to: .group(id))
        return id
    }

    func renameGroup(id: String, to name: String) {
        guard let index = projectGroups.groups.firstIndex(where: { $0.id == id }) else { return }
        projectGroups.groups[index].name = name
    }

    func deleteGroup(id: String) {
        projectGroups.delete(id)
    }

    func toggleShelved(projectID: String) {
        if projectGroups.shelved.remove(projectID) == nil {
            projectGroups.shelved.insert(projectID)
        }
    }

    func toggleShelf(id: String) {
        if openShelves.remove(id) == nil { openShelves.insert(id) }
    }

    func toggleGroupCollapsed(id: String) {
        guard let index = projectGroups.groups.firstIndex(where: { $0.id == id }) else { return }
        projectGroups.groups[index].isCollapsed.toggle()
    }

    /// Up (-1) or down (+1) among the named groups; the default group stays last.
    func moveGroup(id: String, by offset: Int) {
        guard let index = projectGroups.groups.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard projectGroups.groups.indices.contains(destination) else { return }
        projectGroups.groups.swapAt(index, destination)
    }

    private func applySavedProjectOrder(to loadedProjects: [ProjectSummaryViewData]) -> [ProjectSummaryViewData] {
        let savedIDs = savedProjectOrder()
        guard !savedIDs.isEmpty else { return loadedProjects }

        let projectsByID = Dictionary(uniqueKeysWithValues: loadedProjects.map { ($0.id, $0) })
        let savedProjects = savedIDs.compactMap { projectsByID[$0] }
        let savedIDSet = Set(savedIDs)
        let newProjects = loadedProjects.filter { !savedIDSet.contains($0.id) }
        return savedProjects + newProjects
    }

    private func savedProjectOrder() -> [String] {
        defaults.string(forKey: StorageKeys.projectOrder)?
            .split(separator: ",")
            .map(String.init) ?? []
    }

    private func persistProjectOrder() {
        let currentIDs = projects.map(\.id)
        let savedIDs = savedProjectOrder()
        let currentIDSet = Set(currentIDs)
        let preservedIDs = savedIDs.filter { !currentIDSet.contains($0) }
        defaults.set((currentIDs + preservedIDs).joined(separator: ","), forKey: StorageKeys.projectOrder)
    }

    private func removeProjectFromSavedOrder(id: String) {
        let remaining = savedProjectOrder().filter { $0 != id }
        defaults.set(remaining.joined(separator: ","), forKey: StorageKeys.projectOrder)
    }

    @discardableResult
    private func startAndAttachSession(
        projectID: String,
        transport: String,
        targetLabel: String,
        title: String,
        shell: String,
        cwd: String?,
        workspacePath: String,
        command: String? = nil,
        initialInput: String? = nil,
        sshInfo: SSHConnectionInfo? = nil,
        keptOn machine: RemoteMachine? = nil,
        replaying screen: TerminalSnapshotViewData? = nil
    ) async throws -> String {
        let sessionID = try await core.startSession(
            projectId: projectID,
            transport: transport,
            targetLabel: targetLabel,
            title: title,
            shell: shell,
            initialCwd: cwd,
            workspacePath: workspacePath
        )
        let session = SessionViewData(
            id: sessionID,
            title: title,
            targetLabel: targetLabel,
            lastCwd: cwd,
            workspacePath: workspacePath
        )
        if let machine, let sshInfo, let relay = remoteSessions?.open(sessionID, on: sshInfo, machine: machine, replaying: screen) {
            openHost(for: session, command: relay, sshInfo: sshInfo, mayHold: false, isRemote: true)
        } else {
            openHost(for: session, command: command, initialInput: initialInput, sshInfo: sshInfo, mayHold: transport == "local")
        }
        if !allSessions.contains(where: { $0.id == sessionID }) {
            allSessions.append(session)
        }
        // `liveSessions` is the selected project's tab bar, and this can land
        // after the selection moved: restoring a project's tabs takes a round
        // trip each, and clicking another project mid-restore used to pour them
        // into whatever was on screen. The surface stays alive either way — its
        // own project picks it up from the store when it is opened again.
        guard selection.id == projectID else { return sessionID }
        liveSessions.append(session)
        // The grouping is what the tab bar reads through `visibleSessions`, so a
        // tab that is not in it is a tab nobody can see. `newSession` regrouped
        // on its own and restoring did not, which left restored tabs invisible
        // until some unrelated recompute — a cwd report, usually — went past.
        recomputeWorkspaces()
        syncProjectSessionDetails()
        return sessionID
    }

    func newSession(inWorkspacePath: String? = nil) async {
        // The summary, not the detail. Reading an id and a detail in one breath
        // used to file this tab under the project you were going to with the
        // path of the one you came from — and `core.startSession` below writes
        // that row before any guard can catch it. `projects` is keyed by id, so
        // it cannot disagree with itself.
        guard let projectID = selection.id,
              let project = projects.first(where: { $0.id == projectID }) else { return }

        let workspacePath: String
        if let explicit = inWorkspacePath {
            workspacePath = explicit
        } else if let active = activeWorkspacePath,
                  // `activeWorkspacePath` and `workspaces` still describe the
                  // previous project until `apply(detail:)` runs, and the
                  // membership check passes against *its* grouping. Only trust
                  // them once they are this project's — which, now that the
                  // selection is one value, is simply: once its detail landed.
                  selection.detail != nil,
                  workspaces.contains(where: { $0.path == active }) {
            // A new tab belongs to the worktree you are looking at. The
            // membership check keeps a removed worktree from taking the tab
            // somewhere that no longer exists.
            workspacePath = active
        } else {
            workspacePath = project.path.isEmpty
                ? FileManager.default.homeDirectoryForCurrentUser.path
                : project.path
        }

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"

        // SSH projects: use ssh command instead of local shell
        if project.transport == "ssh", var info = SSHConnectionInfo(uri: project.path) {
            // The tab belongs to the worktree the tab bar is showing. That
            // address is a URI on this same host, and its remote path is where
            // the shell has to land.
            let remoteCwd = WorkspaceAddress(workspacePath).remote?.remotePath
            if let remoteCwd { info.remotePath = remoteCwd }
            let machine = await remoteSessions?.prepare(info, asking: self)
            do {
                // `cwd` is a *remote* path on purpose — see the note in
                // `restoreInterruptedTabs`. It is also what the store files as
                // this tab's position, and no OSC 7 will ever refill it.
                let sessionID = try await startAndAttachSession(
                    projectID: projectID,
                    transport: "ssh",
                    targetLabel: info.displayLabel,
                    title: info.displayLabel,
                    shell: shell,
                    cwd: remoteCwd,
                    workspacePath: workspacePath,
                    command: info.sshCommand(installingTerminfo: RemoteTerminfo.bundledSourceBase64),
                    sshInfo: info,
                    keptOn: machine
                )
                guard selection.id == projectID else { return }
                // Regroup before selecting: `activeWorkspacePath`'s observer
                // reads `workspaces`, so a stale grouping would not see the new
                // tab and would bounce the selection to an older one.
                recomputeWorkspaces()
                workspaceSelectedSessions[workspacePath] = sessionID
                activeWorkspacePath = workspacePath
                activeSessionID = sessionID
                pendingSSHReconnectProjectID = nil
            } catch {
                loadErrorMessage = error.localizedDescription
            }
            return
        }
        do {
            let sessionID = try await startAndAttachSession(
                projectID: projectID,
                transport: "local",
                targetLabel: "local",
                title: "Terminal",
                shell: shell,
                cwd: workspacePath,
                workspacePath: workspacePath
            )
            // The selection may have moved while the session was starting; the
            // tab belongs to the project that asked for it, not to this screen.
            guard selection.id == projectID else { return }
            // Regroup before selecting: `activeWorkspacePath`'s observer reads
            // `workspaces`, so a stale grouping would not see the new tab and
            // would bounce the selection to an older one.
            recomputeWorkspaces()
            workspaceSelectedSessions[workspacePath] = sessionID
            activeWorkspacePath = workspacePath
        } catch {
            loadErrorMessage = error.localizedDescription
        }
    }

    func restoreInterruptedTabs(projectID: String) async {
        guard let project = selection.detail,
              project.id == projectID,
              restoreProgress == nil,
              hasOnlyReattachedTabs,
              !project.interruptedSessions.isEmpty else {
            pendingWorkspaceRecoveryProjectID = nil
            return
        }

        let interruptedSessions = project.interruptedSessions
        pendingWorkspaceRecoveryProjectID = nil
        // `selectProject` raises the reconnect offer for an ssh project with no
        // live tabs, and `mainAreaContent` puts that ahead of everything. We are
        // the answer to it: reconnecting is exactly what this is doing. Left
        // standing it hides the progress through the whole ssh restore — the
        // slow one — and outlives it, so closing every tab later offers to
        // reconnect a project that is already connected.
        pendingSSHReconnectProjectID = nil
        restoreProgress = RestoreProgress(projectID: projectID, completed: 0, total: interruptedSessions.count)
        defer { restoreProgress = nil }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"

        for interrupted in interruptedSessions {
            do {
                // Replays the tab's previous screen into scrollback, above the
                // prompt the restored shell is about to print.
                let snapshot = (try? await core.latestSnapshot(sessionID: interrupted.id)) ?? nil

                let sessionID: String
                // Where the tab belongs, which is not where it happened to be
                // standing: a cwd may be any directory inside the worktree.
                let workspacePath = interrupted.workspacePath.isEmpty
                    ? project.path
                    : interrupted.workspacePath
                if project.transport == "ssh", var info = SSHConnectionInfo(uri: project.path) {
                    // Remote shells can't be reopened with a local cwd — land the
                    // ssh session in the directory the tab was last in instead.
                    if let remoteCwd = interrupted.lastCwd, !remoteCwd.isEmpty {
                        info.remotePath = remoteCwd
                    }
                    // `cwd` below is a *remote* path, and it stays that way on
                    // purpose. It is not only Ghostty's working directory — it is
                    // also what `startSession` files as this tab's cwd, and a
                    // remote shell has no Ghostty shell integration to report OSC
                    // 7 and refill it. Passing nil to keep the local surface
                    // honest would cost the tab its place on every later restore.
                    // Ghostty already tolerates the mismatch: a working directory
                    // it cannot open is logged and skipped (`embedded.zig`), and
                    // the remote side is positioned by `info.remotePath` anyway.
                    // The real fix is to stop conflating "where the surface
                    // starts" with "where the tab is", at the Ghostty boundary.
                    let machine = await remoteSessions?.prepare(info, asking: nil)
                    sessionID = try await startAndAttachSession(
                        projectID: projectID,
                        transport: "ssh",
                        targetLabel: interrupted.targetLabel,
                        title: interrupted.title,
                        shell: shell,
                        cwd: interrupted.lastCwd,
                        workspacePath: workspacePath,
                        command: info.sshCommand(
                            replaying: snapshot.flatMap { RestoredScreenReplay.inlineCommand(for: $0) },
                            installingTerminfo: RemoteTerminfo.bundledSourceBase64
                        ),
                        sshInfo: info,
                        keptOn: machine,
                        replaying: snapshot
                    )
                } else {
                    sessionID = try await startAndAttachSession(
                        projectID: projectID,
                        transport: "local",
                        targetLabel: interrupted.targetLabel,
                        title: interrupted.title,
                        shell: shell,
                        cwd: interrupted.lastCwd ?? project.path,
                        workspacePath: workspacePath,
                        initialInput: snapshot.flatMap { RestoredScreenReplay.prepare(snapshot: $0) }
                    )
                }

                workspaceSelectedSessions[workspacePath] = sessionID
                // The tab now lives in `sessionID`. Retiring the row it came from
                // is what stops the next launch restoring it alongside its own
                // replacement — that compounds, doubling tabs every launch.
                try? await core.consumeInterruptedSession(sessionId: interrupted.id)
                restoreProgress?.completed += 1
            } catch {
                loadErrorMessage = error.localizedDescription
                break
            }
        }

        if let index = projects.firstIndex(where: { $0.id == projectID }) {
            projects[index].hasInterruptedSessions = false
        }
        selection.updateDetail(id: projectID) { detail in
            ProjectDetailViewData(
                id: detail.id,
                name: detail.name,
                path: detail.path,
                transport: detail.transport,
                liveSessions: detail.liveSessions,
                interruptedSessions: []
            )
        }
        // Same guard the loop uses on every tab it creates: by the time a
        // restore finishes, the user may be looking at another project, and
        // `liveSessions` is then theirs. Choosing a tab in it moves them off the
        // one they opened on, and `activeSessionID.didSet` drags the sidebar to
        // that tab's worktree after it.
        guard selection.id == projectID else { return }
        recomputeWorkspaces()
        activeSessionID = liveSessions.last?.id
    }

    func newAgentSession(_ agent: AgentKind, resumeID: String? = nil) async {
        // Same pairing as `newSession`, and the transport made it worse: read
        // from the project you came from, leaving a local project for an ssh one
        // opened a local agent shell and recorded it against the remote project.
        guard let projectID = selection.id,
              let project = projects.first(where: { $0.id == projectID }),
              project.transport == "local" else { return }

        let workspacePath = selection.detail != nil
            ? (activeWorkspacePath ?? project.path)
            : project.path
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let command: String = if let resumeID {
            agent.resumeCommand(id: resumeID)
        } else {
            agent.command
        }
        let title = resumeID.map { "\(agent.title) • \(String($0.prefix(8)))" } ?? agent.title

        do {
            let sessionID = try await startAndAttachSession(
                projectID: projectID,
                transport: "local",
                targetLabel: agent.rawValue,
                title: title,
                shell: shell,
                cwd: workspacePath,
                workspacePath: workspacePath,
                command: command
            )
            // The selection may have moved while the session was starting; the
            // tab belongs to the project that asked for it, not to this screen.
            guard selection.id == projectID else { return }
            recomputeWorkspaces()
            activeSessionID = sessionID
            refreshAgentSessions()
        } catch {
            loadErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Worktree lifecycle

    /// Whether the issue sheet can work here: a local project, or a remote
    /// one whose URI says where the repository is.
    static func canCreateIssueWorktree(path: String, transport: String) -> Bool {
        guard transport == "ssh" else { return !path.isEmpty }
        return SSHConnectionInfo(uri: path)?.remotePath != nil
    }

    /// How an issue becomes a worktree — injectable so tests never spawn
    /// claude or ssh.
    var worktreeIssueCreator: (_ projectPath: String, _ issue: String)
        async throws -> ClaudeWorktreeCreator.Creation = {
        try await ClaudeWorktreeCreator.create(projectPath: $0, issue: $1)
    }

    /// The sheet's whole journey: headless claude makes the worktree (over ssh
    /// for a remote project), the mission is filed on the machine that will
    /// read it, and a claude tab opens there told to do so. Returns the error
    /// to show in the sheet, nil on success.
    func createWorktreeFromIssue(_ issue: String) async -> String? {
        guard let project = selection.onScreen,
              Self.canCreateIssueWorktree(path: project.path, transport: project.transport)
        else { return "이 프로젝트에서는 만들 수 없습니다." }
        let issue = issue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !issue.isEmpty else { return "issue를 입력하세요." }

        let creation: ClaudeWorktreeCreator.Creation
        let worktreeKey: String
        do {
            creation = try await worktreeIssueCreator(project.path, issue)
            // Cancelled while claude was working: the worktree may exist (the
            // scan will find it) but nobody asked for a tab in it any more.
            guard !Task.isCancelled else { return nil }
            // claude prints the path as git resolved it; the scan speaks
            // canonical addresses. One spelling, settled at the boundary —
            // two would be two workspaces, one of them holding the new tab
            // where no sidebar row can show it. Idempotent for a URI.
            worktreeKey = WorkspaceAddress(creation.workspaceKey).storageKey
        } catch {
            return error.localizedDescription
        }

        gitWorktreeService.expireCache(for: project.path)
        await gitWorktreeService.refreshWorktrees(for: worktreeProjectPaths)
        // The worktree exists either way; past this point the user has moved
        // on and the tab belongs to a screen that is no longer theirs.
        guard selection.id == project.id else { return nil }
        recomputeWorkspaces()

        // Prompt first: `--add-dir <directories...>` is variadic, and a
        // positional after it is read as another directory — claude then
        // opens with no prompt at all. Verified against the real CLI.
        let prompt = "\(creation.missionPath) 를 읽고 작업을 시작해줘"
        let claudeCommand = "claude \(RemoteShell.quoted(prompt)) --add-dir \(RemoteShell.quoted(creation.missionDirectory))"

        let command: String
        let transport: String
        let cwd: String
        var sshInfo: SSHConnectionInfo?
        if var info = WorkspaceAddress(project.path).remote {
            // The tab connects to the same host, landing in the new worktree.
            info.remotePath = creation.cwd
            command = info.sshCommand(running: claudeCommand,
                                      installingTerminfo: RemoteTerminfo.bundledSourceBase64)
            transport = "ssh"
            // The remote's own raw path — what Ghostty gets and what the store
            // files as this tab's position; no OSC 7 will refill it.
            cwd = creation.cwd
            sshInfo = info
        } else {
            command = claudeCommand
            transport = "local"
            cwd = worktreeKey
        }
        do {
            let sessionID = try await startAndAttachSession(
                projectID: project.id,
                transport: transport,
                targetLabel: AgentKind.claude.rawValue,
                title: AgentKind.claude.title,
                shell: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh",
                cwd: cwd,
                workspacePath: worktreeKey,
                command: command,
                sshInfo: sshInfo
            )
            guard selection.id == project.id else { return nil }
            // Regroup before selecting — the selection observers read `workspaces`.
            recomputeWorkspaces()
            workspaceSelectedSessions[worktreeKey] = sessionID
            activeWorkspacePath = worktreeKey
            activeSessionID = sessionID
            refreshAgentSessions()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func removeWorktree(path: String) async {
        guard let project = selection.detail, !project.path.isEmpty else { return }
        do {
            // Remove first, close after. A remove that fails must not cost the
            // user their terminals — over ssh that failure is routine.
            try await GitWorktreeService.removeWorktree(
                at: WorkspaceAddress(project.path), worktree: WorkspaceAddress(path))
            // By ownership, not by where the tab is standing: a tab belongs to
            // the worktree it was opened in and keeps belonging to it after a
            // `cd`. The old cwd test let a tab that had wandered out survive the
            // directory it lived in, and shut down visitors from other worktrees
            // in its place.
            for session in liveSessions where session.belongs(to: path) {
                closeSession(id: session.id)
            }
            gitWorktreeService.expireCache(for: project.path)
            await gitWorktreeService.refreshWorktrees(for: worktreeProjectPaths)
            recomputeWorkspaces()
        } catch {
            loadErrorMessage = error.localizedDescription
        }
    }

    func closeSession(id: String) {
        guard let host = hosts[id] else {
            // No terminal, because its project was never opened in this run — but
            // its shell is running, and closing the tab is what ends it.
            if sessionHolders?.isRunning(id) == true || remoteSessions?.running().contains(id) == true {
                terminalHostDidClose(sessionID: id, snapshot: TerminalSnapshotViewData(cols: 0, rows: 0, lines: []), closeReason: .userClosed)
            }
            return
        }
        closingSessionIDs.insert(id)
        host.close(sessionID: id)
    }

    // MARK: - Moving a tab to another worktree

    /// The project a tab-bar session belongs to. Drags and menus only start
    /// from the tab bar, so the source is always the project on screen.
    private var moveSourceProject: ProjectSummaryViewData? {
        guard let id = selection.onScreen?.id else { return nil }
        return projects.first { $0.id == id }
    }

    /// Whether two projects live on the same machine. For remote projects the
    /// answer compares who and where ssh connects, not the string spelling.
    private static func onSameHost(_ a: ProjectSummaryViewData, _ b: ProjectSummaryViewData) -> Bool {
        guard a.transport == "ssh" || b.transport == "ssh" else { return true }
        guard a.transport == "ssh", b.transport == "ssh",
              let left = SSHConnectionInfo(uri: a.path),
              let right = SSHConnectionInfo(uri: b.path) else { return false }
        return left.host == right.host && left.user == right.user && left.port == right.port
    }

    /// Everywhere this tab could be refiled to: every worktree of every project
    /// on the same host, minus the one it is in. Unselected projects answer
    /// from the worktree cache, so a remote host that cannot be scanned simply
    /// offers no rows — the same limit its sidebar tree already has.
    func sessionMoveTargets(for session: SessionViewData) -> [SessionMoveTarget] {
        guard let source = moveSourceProject else { return [] }
        let current = WorkspaceAddress(
            session.workspacePath.isEmpty ? source.path : session.workspacePath)
        var targets: [SessionMoveTarget] = []
        for project in orderedProjects where Self.onSameHost(source, project) {
            let rows: [(path: String, branch: String?)]
            if project.id == source.id {
                rows = workspaces.map { ($0.path, workspaces.count > 1 ? $0.branch : nil) }
            } else if let worktrees = gitWorktreeService.worktrees(for: project.path),
                      !worktrees.isEmpty {
                rows = worktrees.map { ($0.path, worktrees.count > 1 ? $0.branch : nil) }
            } else if !project.path.isEmpty {
                rows = [(project.path, nil)]
            } else {
                rows = []
            }
            for row in rows where WorkspaceAddress(row.path) != current {
                targets.append(SessionMoveTarget(
                    projectID: project.id,
                    projectName: project.name,
                    branch: row.branch,
                    workspacePath: row.path
                ))
            }
        }
        return targets
    }

    /// The project rows that light up under a dragged tab. Eligibility does not
    /// depend on which tab is in flight — every draggable tab is the on-screen
    /// project's — which is what lets the sidebar answer before the drop.
    var sessionDropEligibleProjectIDs: Set<String> {
        guard let source = moveSourceProject else { return [] }
        return Set(projects.filter { Self.onSameHost(source, $0) }.map(\.id))
    }

    /// Refiles a tab under another worktree. Ownership only: the shell stays in
    /// its directory, and the visiting-branch pill says so when that is now
    /// somewhere else.
    func moveSession(sessionID: String, to target: SessionMoveTarget) async {
        guard let source = moveSourceProject,
              let session = liveSessions.first(where: { $0.id == sessionID }),
              WorkspaceAddress(session.workspacePath) != WorkspaceAddress(target.workspacePath)
        else { return }

        // The store first: memory forked from a write that never landed would
        // be quietly undone by the next restore.
        do {
            try await core.updateSessionWorkspace(
                sessionId: sessionID,
                projectId: target.projectID,
                workspacePath: target.workspacePath
            )
        } catch {
            loadErrorMessage = error.localizedDescription
            return
        }

        if let index = allSessions.firstIndex(where: { $0.id == sessionID }) {
            allSessions[index].workspacePath = target.workspacePath
        }

        // The user may have switched projects during the write; this screen's
        // lists are then another project's, and the moved tab reaches its new
        // place through the store when either project is opened again.
        guard selection.onScreen?.id == source.id,
              let index = liveSessions.firstIndex(where: { $0.id == sessionID }) else { return }

        let neighbourID = leftNeighbour(of: sessionID)
        let wasActive = activeSessionID == sessionID
        let oldPath = liveSessions[index].workspacePath

        if target.projectID == source.id {
            liveSessions[index].workspacePath = target.workspacePath
        } else {
            let moved = liveSessions.remove(at: index)
            // The target's sidebar row counts through its summary; its live
            // detail follows from the store whenever that project is opened.
            if let t = projects.firstIndex(where: { $0.id == target.projectID }) {
                projects[t].liveSessionDetails.append(SessionSummary(
                    id: moved.id,
                    title: moved.title,
                    targetLabel: moved.targetLabel,
                    lastCwd: moved.lastCwd,
                    workspacePath: target.workspacePath
                ))
                projects[t].liveSessions = projects[t].liveSessionDetails.count
            }
        }
        if workspaceSelectedSessions[oldPath] == sessionID {
            workspaceSelectedSessions[oldPath] = nil
        }
        // Regroup before touching the selection — its observers read `workspaces`.
        recomputeWorkspaces()
        if wasActive {
            // The move sends the tab, not the user: left pointing at the moved
            // tab, `activeSessionID.didSet` would drag the sidebar after it.
            activeSessionID = neighbourID
        }
        syncProjectSessionDetails()
    }

    /// A drop on a sidebar row. A worktree row names its path; a project row
    /// means that project's main worktree — the row *is* that worktree when the
    /// tree is collapsed. Ineligible drops resolve to no target and do nothing.
    func dropSession(sessionID: String, onProjectID projectID: String, workspacePath: String?) async {
        guard let session = liveSessions.first(where: { $0.id == sessionID }),
              let path = workspacePath ?? mainWorkspacePath(ofProjectID: projectID),
              let target = sessionMoveTargets(for: session)
                  .first(where: { $0.projectID == projectID && $0.workspacePath == path })
        else { return }
        await moveSession(sessionID: sessionID, to: target)
    }

    private func mainWorkspacePath(ofProjectID id: String) -> String? {
        guard let project = projects.first(where: { $0.id == id }) else { return nil }
        if selection.onScreen?.id == id,
           let main = workspaces.first(where: \.isMainWorktree) {
            return main.path
        }
        if let worktrees = gitWorktreeService.worktrees(for: project.path),
           let main = worktrees.first(where: \.isMainWorktree) {
            return main.path
        }
        return project.path.isEmpty ? nil : project.path
    }

    /// The tab focus falls to when `sessionID` leaves the bar: its left
    /// neighbour, where the eye already is; only the leftmost hands right.
    /// Answered before the lists change under it.
    private func leftNeighbour(of sessionID: String) -> String? {
        let bar = workspaces.first { $0.sessions.contains { $0.id == sessionID } }?
            .sessions.map(\.id) ?? liveSessions.map(\.id)
        guard let index = bar.firstIndex(of: sessionID) else { return nil }
        var rest = bar
        rest.remove(at: index)
        guard !rest.isEmpty else { return nil }
        return rest[max(0, index - 1)]
    }

    /// The terminal reports its working directory on every prompt, so this is a
    /// hot path — only a real directory change is written through to the store.
    func sessionDidReportCwd(sessionID: String, cwd: String) {
        // `allSessions`, not `liveSessions`: a tab whose project is not on screen
        // still has a running shell that can `cd`. Reading the narrower list
        // dropped those reports and left the store pointing at the old
        // directory, which is where the next restore would bring the tab back.
        guard let index = allSessions.firstIndex(where: { $0.id == sessionID }),
              allSessions[index].lastCwd != cwd else { return }
        allSessions[index].lastCwd = cwd
        if let visible = liveSessions.firstIndex(where: { $0.id == sessionID }) {
            liveSessions[visible].lastCwd = cwd
            recomputeWorkspaces()
        }

        Task { [core] in
            do {
                try await core.updateSessionCwd(sessionId: sessionID, cwd: cwd)
            } catch {
                NSLog("[CodeSpark] cwd update failed for session \(sessionID): \(error)")
            }
        }
    }

    func renameSession(id: String, title: String) async {
        if let index = liveSessions.firstIndex(where: { $0.id == id }) {
            var updated = liveSessions[index]
            updated.title = title
            liveSessions[index] = updated
        }
        do {
            try await core.updateSessionTitle(sessionId: id, newTitle: title)
        } catch {
            NSLog("[CodeSpark] session rename failed: \(error)")
        }
    }

    func selectNextSession() { cycleSession(offset: 1) }
    func selectPreviousSession() { cycleSession(offset: -1) }

    func selectNextWorktree() { cycleWorktree(offset: 1) }
    func selectPreviousWorktree() { cycleWorktree(offset: -1) }

    /// Clicking a sidebar row is otherwise the only way to reach another
    /// worktree, which would strand its tabs whenever the sidebar is hidden.
    private func cycleWorktree(offset: Int) {
        // Mid-switch, `workspaces` are the rows of the project being left.
        guard selection.detail != nil,
              workspaces.count > 1,
              let current = activeWorkspacePath,
              let index = workspaces.firstIndex(where: { $0.path == current }) else { return }
        noteWorktreeChoice()
        activeWorkspacePath = workspaces[(index + offset + workspaces.count) % workspaces.count].path
        // The same blind navigation as a digit, with the digit's manners: open
        // the tree (never fold it) and bring the landed row into view. With the
        // tree folded, the title subtitle used to be the only sign the cycle
        // did anything at all — it read as broken.
        // `onScreen`, not `id` — the cycle walked `workspaces`, and that is
        // whose project those rows belong to.
        if let projectID = selection.onScreen?.id {
            revealWorktrees(projectID: projectID)
            requestSidebarScroll(toProjectID: projectID)
        }
    }

    private func cycleSession(offset: Int) {
        let scope = visibleSessions
        guard let current = activeSessionID,
              let index = scope.firstIndex(where: { $0.id == current }) else { return }
        activeSessionID = scope[(index + offset + scope.count) % scope.count].id
    }

    /// Runs while the app is terminating, so it must finish synchronously.
    ///
    /// Session rows are deliberately left `live`: the next launch reconciles them
    /// to `interrupted`, which is what restore reads. Closing them here is what
    /// used to make restore a coin flip — a closed row is not restorable, and
    /// whether the close landed at all depended on termination timing.
    func saveAllSessionsForRestore() {
        for (sessionID, host) in hosts {
            guard let snapshot = host.extractRestoreSnapshot() else { continue }
            do {
                try core.saveSnapshotForRestore(sessionID: sessionID, snapshot: snapshot)
            } catch {
                NSLog("[CodeSpark] restore snapshot failed for session \(sessionID): \(error)")
            }
        }
    }

    private(set) var closingSessionIDs: Set<String> = []

    func markActiveSessionOutput() {
        // `markOutput()` used to be called here; all it did was stamp a
        // `lastOutputTime` that nothing ever read.
        guard let id = activeSessionID else { return }
        resetDebounce(sessionID: id)
    }

    #if GHOSTTY_FIRST
    func handleSurfacePwd(_ surface: UnsafeMutableRawPointer, cwd: String) {
        guard let (sessionID, _) = hosts.first(where: { _, host in
            (host.surfaceNSView as? GhosttyTerminalSurfaceView)?.surface == surface
        }) else { return }
        sessionDidReportCwd(sessionID: sessionID, cwd: cwd)
    }

    func handleSurfaceNotification(_ surface: UnsafeMutableRawPointer) {
        guard let (sessionID, _) = hosts.first(where: { _, host in
            (host.surfaceNSView as? GhosttyTerminalSurfaceView)?.surface == surface
        }) else { return }
        sessionDidAskForInput(sessionID: sessionID)
    }

    func handleSurfaceClose(_ surfaceView: GhosttyTerminalSurfaceView, processAlive: Bool) {
        guard let (sessionID, _) = hosts.first(where: { _, host in
            host.surfaceNSView === surfaceView
        }) else {
            NSLog("[CodeSpark] surface close for a view no tab owns — nothing reaped")
            return
        }
        surfaceAskedToClose(sessionID: sessionID)
    }

    func handleSurfaceChildExited(_ surface: UnsafeMutableRawPointer) -> Bool {
        guard let (sessionID, _) = hosts.first(where: { _, host in
            (host.surfaceNSView as? GhosttyTerminalSurfaceView)?.surface == surface
        }) else { return false }
        return surfaceProcessDidExit(sessionID: sessionID)
    }
    #endif

    /// A surface whose process is gone asks to be closed at the next key.
    func surfaceAskedToClose(sessionID: String) {
        // A held tab's shell may well be running: `relayDidEnd` finds out.
        guard let host = hosts[sessionID], !closingSessionIDs.contains(sessionID), !isHeld(sessionID: sessionID) else { return }
        let snapshot = host.extractSnapshot()
            ?? TerminalSnapshotViewData(cols: 0, rows: 0, lines: [])
        terminalHostDidClose(sessionID: sessionID, snapshot: snapshot, closeReason: .processExited)
    }

    /// Projects the user has asked to see every worktree of. Not remembered
    /// across launches: it answers "show me the rest, now", and a tree that
    /// reopened permanently unfolded would defeat the folding.
    @Published private(set) var projectsShowingEveryWorktree: Set<String> = []

    // The two writers of the stored properties above live here rather than in
    // `AppModel+Sidebar.swift`: `private(set)` is file-scoped, so the file that
    // owns the storage owns the writes. Everything that only *reads* them moved.

    func revealFoldedWorktrees(projectID: String) {
        projectsShowingEveryWorktree.insert(projectID)
    }

    func toggleWorktrees(projectID: String) {
        if expandedProjectIDs.contains(projectID) {
            expandedProjectIDs.remove(projectID)
        } else {
            expandedProjectIDs.insert(projectID)
        }
        UserDefaults.standard.set(
            expandedProjectIDs.sorted().joined(separator: ","),
            forKey: StorageKeys.expandedProjectIDs
        )
    }

    /// A digit is pressed blind, so the row it lands in may be scrolled out of
    /// view — ask the sidebar to bring it back. Called after the selection has
    /// settled: the landed row is the standing worktree row when one is on
    /// screen (the fold rule keeps it there), the project row otherwise.
    func requestSidebarScroll(toProjectID projectID: String) {
        let rowID: String
        if let path = activeWorkspacePath,
           let group = sidebarGroups.first(where: { $0.project.id == projectID }),
           let row = group.worktrees.first(where: { $0.workspace.path == path }) {
            rowID = row.id
        } else {
            rowID = projectID
        }
        sidebarScrollRequest = SidebarPresenter.ScrollRequest(
            projectID: projectID,
            rowID: rowID,
            generation: (sidebarScrollRequest?.generation ?? 0) + 1
        )
    }

    /// Keep projects[].liveSessionDetails in sync with current liveSessions.
    ///
    /// Keyed on the detail that has landed, because `liveSessions` belongs to
    /// *that* project. `terminalHostDidClose` calls this, so during a switch any
    /// shell exiting stamped the old project's tabs onto the new project's row —
    /// the same field the sidebar reads for every unselected project, and the
    /// one `workspaces(for:)` falls back to.
    func syncProjectSessionDetails() {
        guard let projectID = selection.onScreen?.id,
              let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[index].liveSessionDetails = liveSessions.map { session in
            SessionSummary(id: session.id, title: session.title, targetLabel: session.targetLabel, lastCwd: session.lastCwd, workspacePath: session.workspacePath)
        }
        projects[index].liveSessions = liveSessions.count
    }

    private func clearDetailState() {
        // The selection names the owner of everything emptied below, so it lets
        // go here too — in one place, rather than at each of the callers that
        // used to have to remember. The *choice* survives: a detail that failed
        // to load leaves the project picked and the pane blank, which is what
        // the user did.
        selection.dropDetail()
        activeSessionID = nil
        liveSessions = []
        workspaces = []
        pendingWorkspaceRecoveryProjectID = nil
        worktreeRemovedNotice = nil
    }

}

extension AppModel: RemoteServerAsking {
    func mayKeepShells(on server: String, _ probe: RemoteHolder.Probe) async -> Bool? {
        // One at a time. The tab that comes second is an ordinary one, and the next asks.
        guard remoteQuestion == nil else { return nil }
        return await withCheckedContinuation { remoteQuestion = RemoteQuestion(server: server, probe: probe, answer: $0) }
    }

    func answerRemoteQuestion(_ answer: Bool?) {
        let question = remoteQuestion
        remoteQuestion = nil
        question?.answer.resume(returning: answer)
    }

    func show(remoteActivity: String?) { self.remoteActivity = remoteActivity }
    func show(remoteFailure: String) { loadErrorMessage = remoteFailure }
}

extension AppModel.RemoteQuestion {
    var title: String { "Keep shells running on \(server)?" }

    var message: String {
        var text = "CodeSpark will install a small helper (about 2 MB) in your home folder on this server. Your shells there will keep running when you quit CodeSpark or lose the connection."
        if probe.machine.system == .mac {
            text += "\n\nThat Mac may ask again for permissions such as folder access, for “CodeSpark Sessions”. It asks on its own screen."
        }
        if probe.endsShellsAtLogout {
            text += "\n\nThis server is set to stop programs when you log out, so shells may still end then."
        }
        return text
    }
}

extension AppModel: TerminalHostDelegate {
    func terminalHostDidClose(sessionID: String, snapshot: TerminalSnapshotViewData, closeReason: CloseReasonViewData) {
        // Always clean up global state regardless of which project is selected
        allSessions.removeAll { $0.id == sessionID }
        hosts.removeValue(forKey: sessionID)
        heldTabs.removeValue(forKey: sessionID)?.stopWatching()
        remoteTabs.remove(sessionID)
        relayFailures.removeValue(forKey: sessionID)
        // Closing a tab ends its shell; quitting the app never comes through here.
        if closeReason == .userClosed { sessionHolders?.end(sessionID); remoteSessions?.end(sessionID) }
        closingSessionIDs.remove(sessionID)
        debounceTasks[sessionID]?.cancel()
        debounceTasks.removeValue(forKey: sessionID)
        sessionStates.removeValue(forKey: sessionID)
        checkpointedScreens.removeValue(forKey: sessionID)
        sessionsAwaitingAnswer.remove(sessionID)

        // Update current project's live sessions if applicable
        if liveSessions.contains(where: { $0.id == sessionID }) {
            // Where focus goes next, decided before the tab is gone — the tab
            // bar's order is the only thing that can answer it.
            //
            // The neighbour on the left, which is where the eye already is. It
            // used to be whichever tab was leftmost, so closing the one you were
            // working in threw you to the far end of the bar to walk back. The
            // leftmost tab has nothing on its left and hands over to its right,
            // the tab that is leftmost now.
            let neighbourID = leftNeighbour(of: sessionID)

            liveSessions.removeAll { $0.id == sessionID }
            recomputeWorkspaces()
            if activeSessionID == sessionID {
                activeSessionID = neighbourID
            }
        }
        syncProjectSessionDetails()

        Task { [weak self] in
            do {
                try await self?.core.recordFinalSnapshotAndClose(sessionID: sessionID, snapshot: snapshot, closeReason: closeReason)
                self?.remoteSessions?.rowIsClosed(sessionID)
            } catch {
                NSLog("[CodeSpark] final snapshot failed for session \(sessionID): \(error)")
            }
        }
    }
}
