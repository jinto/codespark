import AppKit
import Foundation

protocol ProjectCoreClientProtocol {
    func createProject(name: String, path: String, transport: String) async throws -> String
    func listProjectSummaries() async throws -> [ProjectSummaryViewData]
    func projectDetail(id: String) async throws -> ProjectDetailViewData
    func renameProject(id: String, newName: String) async throws
    func updateProjectPath(id: String, newPath: String) async throws
    func deleteProject(id: String) async throws
    func startSession(projectId: String, transport: String, targetLabel: String, title: String, shell: String, initialCwd: String?, workspacePath: String) async throws -> String

    // MARK: - Session lifecycle
    func recordFinalSnapshotAndClose(
        sessionID: String,
        snapshot: TerminalSnapshotViewData,
        closeReason: CloseReasonViewData
    ) async throws
    func updateSessionTitle(sessionId: String, newTitle: String) async throws
    func updateSessionCwd(sessionId: String, cwd: String) async throws
    /// Refiles a tab under another workspace — possibly another project's.
    func updateSessionWorkspace(sessionId: String, projectId: String, workspacePath: String) async throws
    func consumeInterruptedSession(sessionId: String) async throws
    /// `running`: sessions whose shells outlived the app. They stay live.
    func reconcileInterruptedSessions(running: Set<String>) async throws
    func recordCheckpointSnapshot(sessionID: String, snapshot: TerminalSnapshotViewData) async throws
    /// Synchronous so it can complete inside `applicationWillTerminate`.
    func saveSnapshotForRestore(sessionID: String, snapshot: TerminalSnapshotViewData) throws
    func latestSnapshot(sessionID: String) async throws -> TerminalSnapshotViewData?
}

enum ProjectCoreClient {
    /// Where the store lives. `CODESPARK_STORE_PATH` overrides it so a UI test
    /// can hand the app a store of its own: without that the suite drives the
    /// developer's real projects, which is why its worktree tests could only
    /// skip — there was no way to put a fixture in front of them — and why they
    /// leaked state into each other through the tabs they opened.
    static var storePath: String {
        if let override = ProcessInfo.processInfo.environment["CODESPARK_STORE_PATH"],
           !override.isEmpty {
            return override
        }
        // The unit-test host is this app, and `live` is built before anything
        // can tell it not to load: it opened the developer's real store.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return NSTemporaryDirectory() + "CodeSparkTests-\(getpid()).sqlite3"
        }
        let appName = Bundle.main.bundleIdentifier ?? "CodeSpark"
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(appName, isDirectory: true)
            .appendingPathComponent("store.sqlite3")
            .path
    }

    static var live: ProjectCoreClientProtocol {
        let appName = Bundle.main.bundleIdentifier ?? "CodeSpark"
        let dbPath = storePath
        do {
            try FileManager.default.createDirectory(
                atPath: (dbPath as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            // Quit and open again right away, and the old one is still saving its
            // screens: give it a moment before taking it for a running app.
            for _ in 0..<15 {
                do { return try LiveProjectCoreClient(storePath: dbPath) } catch is StoreLock.HeldByAnother { usleep(100_000) }
            }
            return try LiveProjectCoreClient(storePath: dbPath)
        } catch let held as StoreLock.HeldByAnother {
            // What opening an app twice does everywhere else: the running one
            // comes forward. Only a holder we can't show needs explaining.
            NSLog("[CodeSpark] \(dbPath) is open in process \(held.pid) — leaving it to that one")
            // Its return value says whether the request was allowed, not whether
            // there is an app to show, so it can't decide this.
            if let running = NSRunningApplication(processIdentifier: held.pid) {
                running.activate()
            } else {
                let alert = NSAlert()
                alert.messageText = "CodeSpark is already running"
                alert.informativeText = "Another copy (process \(held.pid)) has your projects open."
                alert.runModal()
            }
            exit(0)
        } catch {
            NSLog("[CodeSpark] FATAL: Failed to initialize project store at \(dbPath): \(error)")
            let alert = NSAlert()
            alert.messageText = "Cannot open database"
            alert.informativeText = "CodeSpark failed to open its data store. Try removing ~/Library/Application Support/\(appName) and restarting.\n\n\(error.localizedDescription)"
            alert.alertStyle = .critical
            alert.runModal()
            fatalError("Failed to initialize project store: \(error)")
        }
    }
}

/// One app per store. A second one marks every live tab of the first interrupted
/// and restores them as its own. The kernel drops the lock with the process,
/// however it ends, so there is nothing stale to clean up.
final class StoreLock {
    struct HeldByAnother: Error { let pid: pid_t }

    let descriptor: Int32

    init(storePath: String) throws {
        let path = Self.resolved(storePath) + ".lock"
        // Close-on-exec: a shell holding this would keep the store shut after we go.
        descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            var text = [CChar](repeating: 0, count: 16)
            pread(descriptor, &text, 15, 0)
            // `deinit` does not run for an init that throws.
            close(descriptor)
            guard error == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
            throw HeldByAnother(pid: atoi(text))
        }
        ftruncate(descriptor, 0)
        let pid = "\(getpid())"
        pwrite(descriptor, pid, pid.utf8.count, 0)
    }

    deinit { close(descriptor) }

    /// Two spellings of one store must be one lock. The store may not exist yet.
    static func resolved(_ path: String) -> String {
        func real(_ path: String) -> String? {
            guard let p = realpath(path, nil) else { return nil }
            defer { free(p) }
            return String(cString: p)
        }
        if let store = real(path) { return store }
        let name = (path as NSString).lastPathComponent
        let directory = (path as NSString).deletingLastPathComponent
        return ((real(directory) ?? directory) as NSString).appendingPathComponent(name)
    }
}

final class LiveProjectCoreClient: ProjectCoreClientProtocol {
    private let service: OpaquePointer
    private let lock: StoreLock

    init(storePath: String) throws {
        // Before the store: opening it already migrates the schema.
        lock = try StoreLock(storePath: storePath)
        var status = PROJECT_STATUS_OK
        guard let svc = storePath.withCString({ project_service_new($0, &status) }),
              status == PROJECT_STATUS_OK else {
            throw NSError(domain: "ProjectCore", code: Int(status.rawValue), userInfo: [
                NSLocalizedDescriptionKey: "Failed to open project store"
            ])
        }
        self.service = svc
    }

    deinit {
        project_service_free(service)
    }

    func createProject(name: String, path: String, transport: String) async throws -> String {
        var outId: UnsafeMutablePointer<CChar>?
        let cTransport: project_session_transport_t = transport == "ssh"
            ? PROJECT_SESSION_TRANSPORT_SSH
            : PROJECT_SESSION_TRANSPORT_LOCAL
        let status = name.withCString { namePtr in
            path.withCString { pathPtr in
                project_service_create_project(service, namePtr, pathPtr, cTransport, &outId)
            }
        }
        guard status == PROJECT_STATUS_OK, let outId else { throw projectError(status) }
        defer { project_free_string(outId) }
        return String(cString: outId)
    }

    func startSession(projectId: String, transport: String, targetLabel: String, title: String, shell: String, initialCwd: String?, workspacePath: String) async throws -> String {
        var input = project_new_session_t(
            project_id: nil,
            transport: transport == "ssh" ? PROJECT_SESSION_TRANSPORT_SSH : PROJECT_SESSION_TRANSPORT_LOCAL,
            target_label: nil,
            title: nil,
            shell: nil,
            initial_cwd: nil,
            workspace_path: nil
        )
        var outId: UnsafeMutablePointer<CChar>?
        let status = projectId.withCString { projPtr in
            targetLabel.withCString { tlPtr in
                title.withCString { titlePtr in
                    shell.withCString { shellPtr in
                        workspacePath.withCString { wsPtr in
                            input.project_id = projPtr
                            input.target_label = tlPtr
                            input.title = titlePtr
                            input.shell = shellPtr
                            input.workspace_path = wsPtr
                            if let cwd = initialCwd {
                                return cwd.withCString { cwdPtr in
                                    input.initial_cwd = cwdPtr
                                    return project_service_start_session(service, &input, &outId)
                                }
                            } else {
                                return project_service_start_session(service, &input, &outId)
                            }
                        }
                    }
                }
            }
        }
        guard status == PROJECT_STATUS_OK, let outId else { throw projectError(status) }
        defer { project_free_string(outId) }
        return String(cString: outId)
    }

    func listProjectSummaries() async throws -> [ProjectSummaryViewData] {
        var summaries: UnsafeMutablePointer<project_summary_t>?
        var count: Int32 = 0
        let status = project_service_list_project_summaries(service, &summaries, &count)
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
        defer { project_free_summaries(summaries, count) }

        guard let summaries, count > 0 else { return [] }
        return UnsafeBufferPointer(start: summaries, count: Int(count)).map { s in
            let detailCount = Int(s.live_session_detail_count)
            let details: [SessionSummary]
            if let detailPtr = s.live_session_details, detailCount > 0 {
                details = UnsafeBufferPointer(start: detailPtr, count: detailCount).map { d in
                    SessionSummary(
                        id: String(cString: d.id),
                        title: String(cString: d.title),
                        targetLabel: String(cString: d.target_label),
                        lastCwd: d.last_cwd != nil ? String(cString: d.last_cwd) : nil,
                        workspacePath: d.workspace_path != nil ? String(cString: d.workspace_path) : ""
                    )
                }
            } else {
                details = []
            }
            let transportStr: String = s.transport == PROJECT_SESSION_TRANSPORT_SSH ? "ssh" : "local"
            return ProjectSummaryViewData(
                id: String(cString: s.id),
                name: String(cString: s.name),
                path: String(cString: s.path),
                transport: transportStr,
                liveSessions: Int(s.live_sessions),
                recentlyClosedSessions: Int(s.recently_closed_sessions),
                hasInterruptedSessions: s.has_interrupted_sessions,
                liveSessionDetails: details
            )
        }
    }

    func projectDetail(id: String) async throws -> ProjectDetailViewData {
        var detail = project_detail_t()
        let status = id.withCString { project_service_project_detail(service, $0, &detail) }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
        defer { project_free_detail(&detail) }

        let liveSessions = (0..<Int(detail.live_session_count)).map { i -> SessionViewData in
            let s = detail.live_sessions[i]
            return SessionViewData(
                id: String(cString: s.id),
                title: String(cString: s.title),
                targetLabel: String(cString: s.target_label),
                lastCwd: s.last_cwd != nil ? String(cString: s.last_cwd) : nil,
                workspacePath: s.workspace_path != nil ? String(cString: s.workspace_path) : ""
            )
        }

        let interruptedSessions = (0..<Int(detail.interrupted_session_count)).map { i -> SessionSummary in
            let s = detail.interrupted_sessions[i]
            return SessionSummary(
                id: String(cString: s.id),
                title: String(cString: s.title),
                targetLabel: String(cString: s.target_label),
                lastCwd: s.last_cwd != nil ? String(cString: s.last_cwd) : nil,
                workspacePath: s.workspace_path != nil ? String(cString: s.workspace_path) : ""
            )
        }

        let transportStr: String = detail.transport == PROJECT_SESSION_TRANSPORT_SSH ? "ssh" : "local"
        return ProjectDetailViewData(
            id: String(cString: detail.id),
            name: String(cString: detail.name),
            path: String(cString: detail.path),
            transport: transportStr,
            liveSessions: liveSessions,
            interruptedSessions: interruptedSessions
        )
    }

    func updateSessionTitle(sessionId: String, newTitle: String) async throws {
        let status = sessionId.withCString { idPtr in
            newTitle.withCString { titlePtr in
                project_service_update_session_title(service, idPtr, titlePtr)
            }
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    func updateSessionCwd(sessionId: String, cwd: String) async throws {
        let status = sessionId.withCString { idPtr in
            cwd.withCString { cwdPtr in
                project_service_update_session_cwd(service, idPtr, cwdPtr)
            }
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    func updateSessionWorkspace(sessionId: String, projectId: String, workspacePath: String) async throws {
        let status = sessionId.withCString { idPtr in
            projectId.withCString { projectPtr in
                workspacePath.withCString { workspacePtr in
                    project_service_update_session_workspace(service, idPtr, projectPtr, workspacePtr)
                }
            }
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    func consumeInterruptedSession(sessionId: String) async throws {
        let status = sessionId.withCString {
            project_service_consume_interrupted_session(service, $0)
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    func renameProject(id: String, newName: String) async throws {
        let status = id.withCString { idPtr in
            newName.withCString { namePtr in
                project_service_rename_project(service, idPtr, namePtr)
            }
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    func updateProjectPath(id: String, newPath: String) async throws {
        let status = id.withCString { idPtr in
            newPath.withCString { pathPtr in
                project_service_update_project_path(service, idPtr, pathPtr)
            }
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    func deleteProject(id: String) async throws {
        let status = id.withCString { idPtr in
            project_service_delete_project(service, idPtr)
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    // MARK: - Session lifecycle

    func recordFinalSnapshotAndClose(sessionID: String, snapshot: TerminalSnapshotViewData, closeReason: CloseReasonViewData) async throws {
        try recordSnapshot(sessionID: sessionID, snapshot: snapshot, kind: PROJECT_SNAPSHOT_KIND_FINAL)

        let closeStatus = sessionID.withCString { idPtr in
            project_service_close_session(service, idPtr, closeReason.toCReason(), nil)
        }
        guard closeStatus == PROJECT_STATUS_OK else { throw projectError(closeStatus) }
    }

    func reconcileInterruptedSessions(running: Set<String>) async throws {
        let status = Array(running).withCStrings { ids in
            project_service_reconcile_interrupted_sessions(service, ids, Int32(ids.count))
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    func recordCheckpointSnapshot(sessionID: String, snapshot: TerminalSnapshotViewData) async throws {
        guard !snapshot.lines.isEmpty else { return }
        try recordSnapshot(sessionID: sessionID, snapshot: snapshot, kind: PROJECT_SNAPSHOT_KIND_CHECKPOINT)
    }

    func saveSnapshotForRestore(sessionID: String, snapshot: TerminalSnapshotViewData) throws {
        guard !snapshot.lines.isEmpty else { return }
        try recordSnapshot(sessionID: sessionID, snapshot: snapshot, kind: PROJECT_SNAPSHOT_KIND_FINAL)
    }

    func latestSnapshot(sessionID: String) async throws -> TerminalSnapshotViewData? {
        var snapshot = project_snapshot_t()
        var found = false
        let status = sessionID.withCString {
            project_service_latest_snapshot(service, $0, &snapshot, &found)
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
        defer { project_free_snapshot(&snapshot) }
        guard found else { return nil }

        let count = Int(snapshot.line_count)
        let lines: [String] = (0..<count).compactMap { index in
            snapshot.lines?[index].map { String(cString: $0) }
        }
        return TerminalSnapshotViewData(cols: Int(snapshot.cols), rows: Int(snapshot.rows), lines: lines)
    }

    private func recordSnapshot(sessionID: String, snapshot: TerminalSnapshotViewData, kind: project_snapshot_kind_t) throws {
        var cLines = snapshot.lines.map { strdup($0) }
        defer { cLines.forEach { free($0) } }

        let status: project_status_t = cLines.withUnsafeMutableBufferPointer { buf in
            guard let baseAddress = buf.baseAddress, !buf.isEmpty else {
                // Empty buffer — pass nil lines to C API
                var input = project_new_snapshot_t(
                    session_id: nil,
                    kind: kind,
                    cwd: nil,
                    cols: UInt16(snapshot.cols),
                    rows: UInt16(snapshot.rows),
                    lines: nil,
                    line_count: 0
                )
                return sessionID.withCString { idPtr -> project_status_t in
                    input.session_id = idPtr
                    return project_service_record_snapshot(service, &input)
                }
            }

            // Safe: pointer is consumed within withUnsafeMutableBufferPointer scope
            return baseAddress.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) { linesPtr in
                var input = project_new_snapshot_t(
                    session_id: nil,
                    kind: kind,
                    cwd: nil,
                    cols: UInt16(snapshot.cols),
                    rows: UInt16(snapshot.rows),
                    lines: linesPtr,
                    line_count: Int32(buf.count)
                )
                return sessionID.withCString { idPtr -> project_status_t in
                    input.session_id = idPtr
                    return project_service_record_snapshot(service, &input)
                }
            }
        }
        guard status == PROJECT_STATUS_OK else { throw projectError(status) }
    }

    private func projectError(_ status: project_status_t) -> Error {
        NSError(domain: "ProjectCore", code: Int(status.rawValue), userInfo: [
            NSLocalizedDescriptionKey: "Project operation failed (code \(status.rawValue))"
        ])
    }
}
