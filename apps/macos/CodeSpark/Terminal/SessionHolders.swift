import Darwin
import Foundation

/// What a holder tells the app about the shell it keeps.
enum SessionEvent: Equatable {
    case ready(pid_t)
    /// The shell ended. Said before its terminal closes.
    case exited
    /// The holder went away without saying that, or never answered.
    case lost
}

/// The processes that keep shells alive outside the app, one per tab. The model
/// speaks to them only through this; `SessionHolder/holder.c` is the other end.
protocol SessionHolding: AnyObject {
    /// The user's setting. It decides about new tabs only — a shell that is
    /// already running is attached to whatever this says.
    var opensNewTabs: Bool { get }
    func running() -> Set<String>
    func isRunning(_ id: String) -> Bool
    /// What the tab's surface runs, or nil when there is no helper to run.
    /// `attachOnly` never starts a shell: a tab whose holder has just died must
    /// come back with its screen, not as an empty prompt.
    func command(for id: String, attachOnly: Bool) -> String?
    /// Returns a closure that stops listening.
    func watch(_ id: String, _ listener: @escaping @MainActor (SessionEvent) -> Void) -> () -> Void
    /// Returns at once; a holder that doesn't answer must not freeze the app.
    func end(_ id: String)
    /// For quitting, after which nobody is left to tell a holder anything:
    /// comes back once every `end` so far has been delivered, and with `endingAll`
    /// one to each shell still running.
    func finish(endingAll: Bool)
}

final class SessionHolders: SessionHolding {
    private let directory: String
    private let defaults: UserDefaults
    private let helper: () -> URL?
    /// Checking a signature reads the whole bundle; once a launch is enough.
    private lazy var executable = helper()
    private let ending = DispatchGroup()

    init?(store: String, defaults: UserDefaults = .standard, helper: @escaping () -> URL?) {
        guard let directory = SessionHelper.socketDirectory(forStore: store) else { return nil }
        self.directory = directory
        self.defaults = defaults
        self.helper = helper
        // Registered, not `?? true` at the read: `-keepsShellsRunning NO` on the
        // command line arrives as a string, which only `bool(forKey:)` understands.
        defaults.register(defaults: [StorageKeys.keepsShellsRunning: true])
        removeLeftovers()
    }

    /// A holder tidies up after itself, but not after a restart of the Mac. Ids are
    /// never used again, so nobody else would. Only at launch: this app is alone
    /// on the store, and has not started a holder yet.
    private func removeLeftovers() {
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] where file.hasSuffix(".lock") {
            let id = String(file.dropLast(5))
            guard !isRunning(id) else { continue }
            unlink("\(directory)/\(id)")
            unlink("\(directory)/\(file)")
        }
    }

    var opensNewTabs: Bool { defaults.bool(forKey: StorageKeys.keepsShellsRunning) }

    func running() -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return Set(files.filter { $0.hasSuffix(".lock") }.map { String($0.dropLast(5)) }.filter(isRunning))
    }

    func isRunning(_ id: String) -> Bool { holder(of: id) != nil }

    /// Who holds the lock. Asking doesn't take it, so it can't get in the way of
    /// a holder that is just starting.
    private func holder(of id: String) -> pid_t? {
        let file = open("\(directory)/\(id).lock", O_RDWR | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        guard fcntl(file, F_GETLK, &lock) == 0, lock.l_type != Int16(F_UNLCK) else { return nil }
        return lock.l_pid
    }

    func command(for id: String, attachOnly: Bool) -> String? {
        guard let executable else { return nil }
        let parent = (directory as NSString).deletingLastPathComponent
        guard (try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)) != nil
        else { return nil }
        // One simple command: Ghostty puts `exec -l` in front of whatever this is.
        return ([RemoteShell.quoted(executable.path), "open"] + (attachOnly ? ["--attach-only"] : [])
            + [RemoteShell.quoted(directory), RemoteShell.quoted(id)]).joined(separator: " ")
    }

    // MARK: - The control connection

    func watch(_ id: String, _ listener: @escaping @MainActor (SessionEvent) -> Void) -> () -> Void {
        let watch = Watch()
        let path = "\(directory)/\(id)"
        // A thread, not a task: it spends its life blocked in `read`.
        let thread = Thread {
            let say = { (event: SessionEvent) in
                DispatchQueue.main.async { if !watch.isCancelled { MainActor.assumeIsolated { listener(event) } } }
            }
            // The relay is only now starting the holder, and macOS may look a new
            // executable over before letting it run.
            let deadline = Date().addingTimeInterval(20)
            var connection: Int32 = -1
            while connection < 0, !watch.isCancelled, Date() < deadline {
                connection = Self.connect(to: path)
                if connection < 0 { usleep(20_000) }
            }
            guard connection >= 0, watch.adopt(connection) else { return say(.lost) }
            defer { watch.close() }
            var line = ""
            var byte: UInt8 = 0
            while read(connection, &byte, 1) == 1 {
                guard byte == UInt8(ascii: "\n") else { line.unicodeScalars.append(Unicode.Scalar(byte)); continue }
                let words = line.split(separator: " ")
                line = ""
                if words.first == "ready", let pid = words.last.flatMap({ pid_t($0) }) { say(.ready(pid)) }
                if words.first == "exited" { return say(.exited) }
            }
            say(.lost)
        }
        thread.name = "session \(id)"
        thread.stackSize = 128 << 10
        thread.start()
        return watch.cancel
    }

    func end(_ id: String) {
        guard isRunning(id) else { return }
        DispatchQueue.global(qos: .userInitiated).async(group: ending) { self.askToEnd(id) }
    }

    func finish(endingAll: Bool) {
        _ = ending.wait(timeout: .now() + 2)
        let ids = endingAll ? Array(running()) : []
        // Side by side: each may take the full wait of a holder that is stuck.
        DispatchQueue.concurrentPerform(iterations: ids.count) { askToEnd(ids[$0]) }
    }

    private func askToEnd(_ id: String) {
        guard let pid = holder(of: id) else { return }
        let connection = Self.connect(to: "\(directory)/\(id)")
        guard connection >= 0 else {
            // Another version's holder won't take the request, a stuck one can't.
            // Without the process its terminal hangs up, which is the same end.
            kill(pid, SIGTERM)
            return
        }
        _ = Darwin.write(connection, "E", 1)
        close(connection)
    }

    /// A control connection the holder has accepted, or -1.
    private static func connect(to path: String) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let fits = path.withCString { source in
            withUnsafeMutableBytes(of: &address.sun_path) { target -> Bool in
                strlcpy(target.baseAddress!.assumingMemoryBound(to: CChar.self), source, target.count) < target.count
            }
        }
        let connection = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fits, connection >= 0 else { return -1 }
        _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // A holder that is alive but stuck accepts and never speaks.
        var patience = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(connection, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        let version: UInt8 = 1, accepted: UInt8 = 1
        var status: UInt8 = 0
        guard connected, Darwin.write(connection, [version, UInt8(ascii: "C")], 2) == 2,
              read(connection, &status, 1) == 1, status == accepted else { close(connection); return -1 }
        // From here on silence is normal: the shell is just running.
        patience.tv_sec = 0
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        return connection
    }

    /// Closing a descriptor another thread is reading doesn't wake it; shutting
    /// the socket down does, and then the reader closes it.
    private final class Watch: @unchecked Sendable {
        private let lock = NSLock()
        private var connection: Int32 = -1
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func adopt(_ new: Int32) -> Bool {
            lock.withLock {
                if cancelled { Darwin.close(new); return false }
                connection = new
                return true
            }
        }
        func close() { lock.withLock { Darwin.close(connection); connection = -1 } }
        func cancel() { lock.withLock { cancelled = true; if connection >= 0 { shutdown(connection, SHUT_RDWR) } } }
    }
}
