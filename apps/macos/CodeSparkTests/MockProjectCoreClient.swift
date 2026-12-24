import Foundation
@testable import CodeSpark

final class MockProjectCoreClient: ProjectCoreClientProtocol {
    private let summaries: [ProjectSummaryViewData]
    private var detailsByID: [String: ProjectDetailViewData]
    private let detailErrorsByID: [String: Error]
    private let detailLatencyByID: [String: UInt64]
    private(set) var closedSessionIDs: [String] = []
    private(set) var recordedCwds: [(sessionId: String, cwd: String)] = []
    private(set) var movedSessions: [(sessionId: String, projectId: String, workspacePath: String)] = []
    private(set) var startedSessions: [(initialCwd: String?, workspacePath: String)] = []
    private(set) var savedRestoreSnapshots: [String] = []
    var snapshotsBySessionID: [String: TerminalSnapshotViewData] = [:]
    private(set) var consumedInterruptedSessions: [String] = []
    private(set) var renamedProjects: [(id: String, newName: String)] = []
    private(set) var updatedProjectPaths: [(id: String, newPath: String)] = []
    private(set) var deletedProjectIDs: [String] = []
    private var sessionCounter = 0

    init(
        summaries: [ProjectSummaryViewData],
        details: [ProjectDetailViewData] = [],
        detailErrorsByID: [String: Error] = [:],
        detailLatencyByID: [String: UInt64] = [:]
    ) {
        self.summaries = summaries
        self.detailsByID = Self.makeDetailsMap(details)
        self.detailErrorsByID = detailErrorsByID
        self.detailLatencyByID = detailLatencyByID
    }

    func createProject(name: String, path: String, transport: String) async throws -> String {
        "mock-project-id"
    }

    /// Fires as a session is created, so a test can move the selection the way a
    /// user does while a restore is still running.
    var onStartSession: (() -> Void)?

    func startSession(projectId: String, transport: String, targetLabel: String, title: String, shell: String, initialCwd: String?, workspacePath: String) async throws -> String {
        onStartSession?()
        sessionCounter += 1
        startedSessions.append((initialCwd: initialCwd, workspacePath: workspacePath))
        let id = "mock-session-\(sessionCounter)"
        // The store keeps the session, so a project reopened later comes back
        // with its tabs. Without this the mock forgets them and any test about
        // returning to a project passes for the wrong reason.
        if let detail = detailsByID[projectId] {
            detailsByID[projectId] = ProjectDetailViewData(
                id: detail.id,
                name: detail.name,
                path: detail.path,
                transport: detail.transport,
                liveSessions: detail.liveSessions + [
                    SessionViewData(
                        id: id,
                        title: title,
                        targetLabel: targetLabel,
                        lastCwd: initialCwd,
                        workspacePath: workspacePath
                    )
                ],
                interruptedSessions: detail.interruptedSessions
            )
        }
        return id
    }

    func listProjectSummaries() async throws -> [ProjectSummaryViewData] {
        summaries
    }

    func projectDetail(id: String) async throws -> ProjectDetailViewData {
        if let detailLatency = detailLatencyByID[id] {
            // A round trip that is already out does not come back early because
            // the caller lost interest — it lands when it lands. A plain
            // `Task.sleep` here returns the instant the task is cancelled, which
            // hides every fault that lives in the window *after* a supersede.
            await Task.detached { try? await Task.sleep(nanoseconds: detailLatency) }.value
        }

        if let detailError = detailErrorsByID[id] {
            throw detailError
        }

        guard let detail = detailsByID[id] else {
            throw CocoaError(.fileNoSuchFile)
        }
        return detail
    }

    /// On the main actor, like the tests that watch it: off it, a test spinning on
    /// `closedSessionIDs` could look between that append and the detail update.
    @MainActor
    func recordFinalSnapshotAndClose(
        sessionID: String,
        snapshot: TerminalSnapshotViewData,
        closeReason: CloseReasonViewData
    ) async throws {
        closedSessionIDs.append(sessionID)
        for (projectID, detail) in detailsByID where detail.liveSessions.contains(where: { $0.id == sessionID }) {
            detailsByID[projectID] = ProjectDetailViewData(
                id: detail.id,
                name: detail.name,
                path: detail.path,
                transport: detail.transport,
                liveSessions: detail.liveSessions.filter { $0.id != sessionID },
                interruptedSessions: detail.interruptedSessions
            )
        }
    }

    private(set) var reconciledRunning: [Set<String>] = []
    var onReconcile: () -> Void = {}
    func reconcileInterruptedSessions(running: Set<String>) async throws {
        reconciledRunning.append(running)
        onReconcile()
    }

    func recordCheckpointSnapshot(sessionID: String, snapshot: TerminalSnapshotViewData) async throws { }

    func saveSnapshotForRestore(sessionID: String, snapshot: TerminalSnapshotViewData) throws {
        savedRestoreSnapshots.append(sessionID)
    }

    var onLatestSnapshot: @MainActor () async -> Void = {}
    func latestSnapshot(sessionID: String) async throws -> TerminalSnapshotViewData? {
        await onLatestSnapshot()
        return snapshotsBySessionID[sessionID]
    }

    func updateSessionTitle(sessionId: String, newTitle: String) async throws { }

    func updateSessionCwd(sessionId: String, cwd: String) async throws {
        recordedCwds.append((sessionId: sessionId, cwd: cwd))
    }

    func updateSessionWorkspace(sessionId: String, projectId: String, workspacePath: String) async throws {
        movedSessions.append((sessionId: sessionId, projectId: projectId, workspacePath: workspacePath))
    }

    func consumeInterruptedSession(sessionId: String) async throws {
        consumedInterruptedSessions.append(sessionId)
    }

    func renameProject(id: String, newName: String) async throws {
        renamedProjects.append((id: id, newName: newName))
    }

    func updateProjectPath(id: String, newPath: String) async throws {
        updatedProjectPaths.append((id: id, newPath: newPath))
    }

    func deleteProject(id: String) async throws {
        deletedProjectIDs.append(id)
    }

    private static func makeDetailsMap(
        _ details: [ProjectDetailViewData]
    ) -> [String: ProjectDetailViewData] {
        Dictionary(uniqueKeysWithValues: details.map { ($0.id, $0) })
    }

    static func projectWithOneLiveSession() -> MockProjectCoreClient {
        MockProjectCoreClient(
            summaries: [
                ProjectSummaryViewData(
                    id: "ws-release",
                    name: "release",
                    path: "/tmp/release",
                    transport: "local",
                    liveSessions: 1,
                    recentlyClosedSessions: 0,
                    hasInterruptedSessions: false,
                    liveSessionDetails: []
                )
            ],
            details: [ProjectDetailViewData(
                id: "ws-release",
                name: "release",
                path: "/tmp/release",
                transport: "local",
                liveSessions: [
                    SessionViewData(
                        id: "session-prod",
                        title: "prod logs",
                        targetLabel: "prod",
                        lastCwd: "/srv/app"
                    )
                ],
                interruptedSessions: []
            )]
        )
    }

    static func projectWithInterruptedSession() -> MockProjectCoreClient {
        MockProjectCoreClient(
            summaries: [
                ProjectSummaryViewData(
                    id: "ws-spark3",
                    name: "spark3",
                    path: "/Users/jinto/projects/spark3",
                    transport: "local",
                    liveSessions: 0,
                    recentlyClosedSessions: 1,
                    hasInterruptedSessions: true,
                    liveSessionDetails: []
                )
            ],
            details: [ProjectDetailViewData(
                id: "ws-spark3",
                name: "spark3",
                path: "/Users/jinto/projects/spark3",
                transport: "local",
                liveSessions: [],
                interruptedSessions: [
                    SessionSummary(
                        id: "session-interrupted",
                        title: "Terminal",
                        targetLabel: "local",
                        lastCwd: "/Users/jinto/projects/spark3"
                    )
                ]
            )]
        )
    }
}
