#if GHOSTTY_FIRST
import AppKit
import GhosttyKit
import os

@MainActor
final class GhosttyRuntime {
    static let shared = GhosttyRuntime()

    private(set) var app: ghostty_app_t?

    /// Called on main thread when Ghostty processes terminal output (wakeup → tick).
    var onTerminalOutput: (() -> Void)?

    /// Called on main thread when Ghostty requests a surface close (process exit or close action).
    /// Parameters: the surface view that should close, and whether the process is still alive.
    var onSurfaceClose: ((GhosttyTerminalSurfaceView, Bool) -> Void)?

    /// Called on main thread when a shell reports its working directory (OSC 7).
    /// Identifies the tab by raw surface pointer — `ghostty_surface_userdata`
    /// comes back nil for embedded surfaces, so the NSView is not reachable here.
    var onSurfacePwd: ((UnsafeMutableRawPointer, String) -> Void)?

    /// Called on main thread when a program in a tab posts a notification
    /// (OSC 9 / OSC 777) — Claude Code's way of saying it is waiting on an answer.
    var onSurfaceNotification: ((UnsafeMutableRawPointer) -> Void)?

    /// A surface's process ended. Returns whether we take it from here; otherwise
    /// Ghostty prints its own message.
    var onSurfaceChildExited: (@MainActor (UnsafeMutableRawPointer) -> Bool)?

    /// Coalesces wakeup signals: skip dispatch if a tick is already queued.
    /// Uses os_unfair_lock for thread-safe access from Ghostty's C runtime thread.
    private let tickLock = OSAllocatedUnfairLock(initialState: false)

    deinit {
        if let app {
            ghostty_app_free(app)
        }
    }

    func initialize() {
        guard app == nil else { return }
        // Skip Ghostty initialization in unit test environment
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        // Ghostty injects shell integration — and with it OSC 7 cwd reporting —
        // only when it can find its resources. It has no terminfo bundle to climb
        // to here, so point it at the copy the build phase drops in.
        if let resources = Bundle.main.resourceURL?.appendingPathComponent("ghostty", isDirectory: true),
           FileManager.default.fileExists(atPath: resources.appendingPathComponent("shell-integration").path) {
            setenv("GHOSTTY_RESOURCES_DIR", resources.path, 1)
        } else {
            NSLog("GhosttyRuntime: shell integration missing from bundle — cwd tracking disabled")
        }

        // Must call ghostty_init before any other API
        let initResult = ghostty_init(0, nil)
        guard initResult == 0 else {
            NSLog("GhosttyRuntime: ghostty_init failed with code \(initResult)")
            return
        }

        let config = ghostty_config_new()
        defer { ghostty_config_free(config) }

        // Apply font settings via temp config file
        let fontConfig = TerminalFontSettings.buildConfigString()
        let tempPath = NSTemporaryDirectory() + "codespark-ghostty-\(ProcessInfo.processInfo.processIdentifier).conf"
        try? fontConfig.write(toFile: tempPath, atomically: true, encoding: .utf8)
        tempPath.withCString { ghostty_config_load_file(config, $0) }
        ghostty_config_finalize(config)

        var runtime = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: false,
            wakeup_cb: { userdata in
                guard let userdata else { return }
                let rt = Unmanaged<GhosttyRuntime>.fromOpaque(userdata).takeUnretainedValue()
                let alreadyPending = rt.tickLock.withLock { pending -> Bool in
                    if pending { return true }
                    pending = true
                    return false
                }
                guard !alreadyPending else { return }
                DispatchQueue.main.async {
                    guard let app = rt.app else {
                        rt.tickLock.withLock { $0 = false }
                        return
                    }
                    ghostty_app_tick(app)
                    rt.onTerminalOutput?()
                    // Yield one run-loop pass before allowing the next tick,
                    // so user events (Cmd+Tab, mouse) aren't starved by heavy output.
                    RunLoop.main.perform { rt.tickLock.withLock { $0 = false } }
                }
            },
            action_cb: { _, target, action in
                if action.tag == GHOSTTY_ACTION_DESKTOP_NOTIFICATION,
                   target.tag == GHOSTTY_TARGET_SURFACE,
                   let surface = target.target.surface {
                    DispatchQueue.main.async {
                        GhosttyRuntime.shared.onSurfaceNotification?(surface)
                    }
                    return true
                }
                // Answered on the spot — Ghostty acts on the return value. It asks
                // from `ghostty_app_tick`, which only the main thread runs.
                if action.tag == GHOSTTY_ACTION_SHOW_CHILD_EXITED,
                   target.tag == GHOSTTY_TARGET_SURFACE,
                   let surface = target.target.surface {
                    return MainActor.assumeIsolated { GhosttyRuntime.shared.onSurfaceChildExited?(surface) ?? false }
                }
                guard action.tag == GHOSTTY_ACTION_PWD,
                      target.tag == GHOSTTY_TARGET_SURFACE,
                      let surface = target.target.surface,
                      let pwd = action.action.pwd.pwd else { return false }
                let path = String(cString: pwd)
                DispatchQueue.main.async {
                    GhosttyRuntime.shared.onSurfacePwd?(surface, path)
                }
                return true
            },
            // We never serve clipboard reads (paste goes through our own path).
            // UNSUPPORTED is the old `false`: the request isn't started, and a
            // Kitty clipboard client hears ENOSYS instead of waiting forever.
            read_clipboard_cb: { _, _, _, _, _, _ in GHOSTTY_CLIPBOARD_READ_UNSUPPORTED },
            confirm_read_clipboard_cb: { _, _, _, _ in },
            write_clipboard_cb: { _, loc, content, len, _ in
                guard loc == GHOSTTY_CLIPBOARD_STANDARD else { return }
                guard let content, len > 0 else { return }
                // `len` representations, any order (a Kitty clipboard write may
                // put an image first). We only carry text.
                let items = UnsafeBufferPointer(start: content, count: len)
                let item = items.first { $0.mime.map { String(cString: $0) } == "text/plain" } ?? items[0]
                // Not NUL-terminated since the pinned Ghostty grew `len`: reading
                // it as a C string runs past the buffer. The compiler can't see
                // this — adding a field breaks nothing at the call site.
                guard let data = item.data,
                      let text = String(bytes: UnsafeRawBufferPointer(start: data, count: item.len),
                                        encoding: .utf8) else { return }
                // Decode first: a payload we can't read leaves the clipboard alone.
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            },
            close_surface_cb: { userdata, processAlive in
                // Ghostty asks for a close exactly once per dead shell. If the
                // pointer is missing the tab can never be reaped, and there is
                // nothing on screen to say so — this line is what the diagnosis
                // of the frozen ssh tab spent its time missing.
                guard let userdata else {
                    NSLog("[CodeSpark] close_surface_cb with no userdata — the tab cannot be reaped")
                    return
                }
                let surfaceView = Unmanaged<GhosttyTerminalSurfaceView>.fromOpaque(userdata).takeUnretainedValue()
                DispatchQueue.main.async {
                    GhosttyRuntime.shared.onSurfaceClose?(surfaceView, processAlive)
                }
            }
        )

        app = ghostty_app_new(&runtime, config)
        if app == nil {
            NSLog("GhosttyRuntime: ghostty_app_new failed")
        }
    }
}
#endif
