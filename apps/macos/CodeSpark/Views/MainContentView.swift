import SwiftUI

struct MainContentView: View {
    @ObservedObject var model: AppModel
    var onToggleSidebar: (() -> Void)?
    @State private var showCloseSessionAlert = false

    var body: some View {
        Group {
        if let project = model.selection.onScreen {
            VStack(spacing: 0) {
                SessionTabBarView(
                    sessions: model.visibleSessions,
                    activeSessionID: model.activeSessionID,
                    onSelect: { id in model.activeSessionID = id },
                    onClose: { id in model.closeSession(id: id) },
                    onNew: { Task { await model.newSession() } },
                    visitingBranch: { model.visitingBranch(for: $0) },
                    moveTargets: { model.sessionMoveTargets(for: $0) },
                    onMove: { id, target in Task { await model.moveSession(sessionID: id, to: target) } }
                )
                .frame(height: 24)

                Divider().background(AppTheme.divider)

                // Once the first tab is back the terminal takes the room, so what
                // is still coming is said in a strip above it.
                if let progress = model.restoreBannerProgress {
                    restoreBanner(progress)
                    Divider().background(AppTheme.divider)
                }

                if let activity = model.remoteActivity {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
                        Text(activity)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("remoteActivity")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AppTheme.surfaceBackground)
                    Divider().background(AppTheme.divider)
                }

                if let notice = model.worktreeRemovedNoticeOnScreen {
                    worktreeRemovedBanner(notice)
                    Divider().background(AppTheme.divider)
                }

                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        switch model.mainAreaContent {
                        case .sshReconnect:
                            sshReconnectState
                        case .restoring(let progress):
                            // Nothing to show yet, but tabs are on their way —
                            // "No sessions yet" would be a lie, and an invitation
                            // to open one on top of them.
                            restoringState(progress)
                        case .empty:
                            // The tab bar's worktree, not the project: a worktree
                            // with no tabs has to offer to make one even while a
                            // sibling still has terminals running.
                            emptyState
                        case .terminals:
                            terminalContent
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                }
            }
            .background(AppTheme.surfaceBackground)
        } else {
            VStack(spacing: 16) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 48))
                    .foregroundStyle(.quaternary)
                Text("No projects open")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Button("Open Project...") {
                    Task { await model.createProjectFromFolder() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                if let err = model.loadErrorMessage {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppTheme.surfaceBackground)
        }
        } // Group
        .sheet(isPresented: $model.showNewWorktreeSheet) {
            AddWorktreeSheet(
                onCreate: { issue in await model.createWorktreeFromIssue(issue) },
                onDismiss: { model.showNewWorktreeSheet = false }
            )
        }
        .onChange(of: model.pendingCloseSessionID) { _, newValue in
            showCloseSessionAlert = newValue != nil
        }
        .alert("Project already exists",
               isPresented: Binding(get: { model.duplicateProjectName != nil },
                                    set: { if !$0 { model.duplicateProjectName = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This location is already the project \u{201C}\(model.duplicateProjectName ?? "")\u{201D}.")
        }
        .alert("Shells are running without a tab",
               isPresented: Binding(get: { !model.straySessionIDs.isEmpty },
                                    set: { if !$0 { model.straySessionIDs = [] } })) {
            Button("End Them", role: .destructive) { model.endStraySessions() }
            Button("Leave Running", role: .cancel) { model.straySessionIDs = [] }
        } message: {
            Text("\(model.straySessionIDs.count) left from an earlier run. Ending them stops whatever is running in them.")
        }
        .alert(model.remoteQuestion?.title ?? "",
               isPresented: Binding(get: { model.remoteQuestion != nil },
                                    set: { _ in }),   // the buttons answer; this may come before them
               presenting: model.remoteQuestion) { _ in
            Button("Install") { model.answerRemoteQuestion(true) }
            Button("Not on This Server") { model.answerRemoteQuestion(false) }
            // Escape, and the only answer that is not remembered.
            Button("Not Now", role: .cancel) { model.answerRemoteQuestion(nil) }
        } message: { Text($0.message) }
        .alert("Close session?", isPresented: $showCloseSessionAlert) {
            Button("Close", role: .destructive) {
                if let id = model.pendingCloseSessionID {
                    model.closeSession(id: id)
                }
                model.pendingCloseSessionID = nil
            }
            Button("Cancel", role: .cancel) {
                model.pendingCloseSessionID = nil
            }
        } message: {
            Text("This will close the terminal process.")
        }
        .confirmationDialog(
            "Choose session",
            isPresented: Binding(
                get: { model.pendingWorkspaceRecoveryProjectID != nil },
                set: { if !$0 { model.pendingWorkspaceRecoveryProjectID = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let projectID = model.pendingWorkspaceRecoveryProjectID,
               let project = model.selection.onScreen,
               project.id == projectID {
                let interruptedCount = project.interruptedSessions.count
                if model.hasOnlyReattachedTabs && interruptedCount > 0 {
                    Button("Restore \(interruptedCount) tab\(interruptedCount == 1 ? "" : "s")") {
                        Task { await model.restoreInterruptedTabs(projectID: projectID) }
                    }
                }

                Button("New Terminal") {
                    model.pendingWorkspaceRecoveryProjectID = nil
                    Task { await model.newSession() }
                }

                Button("New Claude session") {
                    model.pendingWorkspaceRecoveryProjectID = nil
                    Task { await model.newAgentSession(.claude) }
                }

                ForEach(model.resumableAgentSessions.filter { $0.agent == .claude }) { session in
                    Button("Resume \(session.label)") {
                        model.pendingWorkspaceRecoveryProjectID = nil
                        Task { await model.newAgentSession(.claude, resumeID: session.id) }
                    }
                }

                Button("New Codex session") {
                    model.pendingWorkspaceRecoveryProjectID = nil
                    Task { await model.newAgentSession(.codex) }
                }

                ForEach(model.resumableAgentSessions.filter { $0.agent == .codex }) { session in
                    Button("Resume \(session.label)") {
                        model.pendingWorkspaceRecoveryProjectID = nil
                        Task { await model.newAgentSession(.codex, resumeID: session.id) }
                    }
                }
            }

            Button("Cancel", role: .cancel) {
                model.pendingWorkspaceRecoveryProjectID = nil
            }
        } message: {
            Text("Choose what to open in this workspace.")
        }
    }

    private var terminalContent: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(model.allSessions) { session in
                    #if GHOSTTY_FIRST
                    if let surfaceView = model.hosts[session.id]?.surfaceNSView as? GhosttyTerminalSurfaceView {
                        TerminalSurfaceHostView(surfaceView: surfaceView, isActive: session.id == model.activeSessionID)
                            // A tab can be given a new surface; without this SwiftUI keeps the old one up.
                            .id(ObjectIdentifier(surfaceView))
                    }
                    #else
                    TerminalSurfaceHostView(session: session, isActive: session.id == model.activeSessionID)
                        .opacity(session.id == model.activeSessionID ? 1 : 0)
                    #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        }
    }

    private var sshReconnectState: some View {
        VStack(spacing: 16) {
            Image(systemName: "network")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("SSH Project")
                .font(.headline)
                .foregroundStyle(.secondary)
            if let info = model.selection.onScreen.flatMap({ SSHConnectionInfo(uri: $0.path) }) {
                Text(info.displayLabel)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Button("Connect") {
                Task { await model.newSession() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A bar that is simply as long as the fraction says. `ProgressView(value:)`
    /// animates towards its value and gets rebuilt on every count, so it sat at
    /// empty through a whole restore while the label beside it read "5 of 6".
    private func progressBar(_ fraction: Double, width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.12))
            Capsule()
                .fill(AppTheme.accent)
                .frame(width: max(0, min(1, fraction)) * width)
        }
        .frame(width: width, height: height)
    }

    /// The whole area, while there is not yet a terminal to put in it.
    private func restoringState(_ progress: AppModel.RestoreProgress) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("Restoring terminals")
                .font(.headline)
                .foregroundStyle(.secondary)
            progressBar(progress.fraction, width: 220, height: 5)
            Text("\(progress.completed) of \(progress.total)")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .accessibilityIdentifier("restoreProgressCount")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A strip above a terminal that is already back, for the ones that are not.
    private func restoreBanner(_ progress: AppModel.RestoreProgress) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.small)
                .scaleEffect(0.6)
                .frame(width: 12, height: 12)
            Text("Restoring terminals — \(progress.completed) of \(progress.total)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityIdentifier("restoreBannerCount")
            progressBar(progress.fraction, width: 120, height: 4)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(AppTheme.surfaceBackground)
    }

    /// Said where the eye already is: the tab is in front, but in a new place.
    private func worktreeRemovedBanner(_ notice: AppModel.WorktreeRemovedNotice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text("Worktree \u{2018}\(notice.branch)\u{2019} was removed \u{2014} \(notice.movedTabs == 1 ? "its tab" : "\(notice.movedTabs) tabs") moved to \(notice.into)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("worktreeRemovedBanner")
            Spacer(minLength: 0)
            Button { model.dismissWorktreeRemovedNotice() } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(AppTheme.surfaceBackground)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "terminal")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("No sessions yet")
                .font(.headline)
                .foregroundStyle(.secondary)
            Button("New Terminal") {
                Task { await model.newSession() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

}
