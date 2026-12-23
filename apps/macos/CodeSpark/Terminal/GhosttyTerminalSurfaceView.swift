#if GHOSTTY_FIRST
import AppKit
import GhosttyKit

class GhosttyTerminalSurfaceView: NSView, NSTextInputClient {
    private(set) var surface: ghostty_surface_t?

    // IME composition state
    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?

    /// Set when this surface belongs to an SSH session — enables remote image paste via scp.
    var sshConnectionInfo: SSHConnectionInfo?

    /// What libghostty was last told about our focus, so we only tell it changes.
    /// libghostty creates a surface focused (`renderer/Thread.zig`), so do we —
    /// starting from `false` meant a tab that never had the keyboard never heard
    /// `set_focus(false)`, and kept its display link running at the refresh rate.
    private var surfaceFocused = true

    /// What libghostty was last told about being on screen. Born `true` like the
    /// renderer (`visible: bool = true`), for the same reason as `surfaceFocused`:
    /// a tab that never reaches the screen must still hear `false`, or it keeps
    /// its GPU render targets (~170MB a tab at 4K) for the app's whole life.
    private var surfaceVisible = true

    /// Called on every key press that reaches this terminal.
    var onKeyDown: (() -> Void)?

    /// Our window's key notifications, while we are in one.
    private var windowKeyObservers: [NSObjectProtocol] = []

    init(
        app: ghostty_app_t,
        workingDirectory: String?,
        command: String?,
        initialInput: String? = nil,
        environment: [String: String] = [:]
    ) {
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        autoresizingMask = [.width, .height]

        surface = Self.createSurface(
            app: app,
            view: self,
            workingDirectory: workingDirectory,
            command: command,
            initialInput: initialInput,
            environment: environment
        )
        // A project opens all its tabs at once and only one gets the keyboard.
        // The rest must hear they don't have it, or they draw every vsync.
        surfaceFocusDidChange(false)
        // No window yet, so this says `false`: a tab that is never shown never
        // builds its render targets at all.
        syncVisibility()
    }

    private static func createSurface(
        app: ghostty_app_t,
        view: GhosttyTerminalSurfaceView,
        workingDirectory: String?,
        command: String?,
        initialInput: String?,
        environment: [String: String]
    ) -> ghostty_surface_t? {
        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform = ghostty_platform_u(
            macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(view).toOpaque())
        )
        // The tab this surface belongs to, for `close_surface_cb`. The `nsview`
        // above is not it — Ghostty draws into that and never hands it back; the
        // only pointer a callback receives is whatever we put here. Left unset,
        // the close callback got nil and returned at its first line, so a shell
        // that exited — `exit`, or an ssh connection that dropped — printed
        // "Process exited. Press any key to close the terminal." and then the
        // tab sat there forever: the key press routes to the same close, and it
        // was dropped too. Unretained on purpose, like `nsview`: the view owns
        // the surface and frees it in `deinit`, so no callback outlives it.
        config.userdata = Unmanaged.passUnretained(view).toOpaque()
        config.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
        config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW

        let keys = Array(environment.keys)
        let values = keys.map { environment[$0] ?? "" }
        return keys.withCStrings { keyPointers in
            values.withCStrings { valuePointers in
                var variables = zip(keyPointers, valuePointers).map {
                    ghostty_env_var_s(key: $0.0, value: $0.1)
                }
                let variableCount = variables.count
                return variables.withUnsafeMutableBufferPointer { buffer in
                    config.env_vars = buffer.baseAddress
                    config.env_var_count = variableCount

                    func create() -> ghostty_surface_t? {
                        switch (workingDirectory, command) {
                        case let (cwd?, cmd?):
                            return cwd.withCString { cwdPtr in
                                cmd.withCString { cmdPtr in
                                    config.working_directory = cwdPtr
                                    config.command = cmdPtr
                                    return ghostty_surface_new(app, &config)
                                }
                            }
                        case let (cwd?, nil):
                            return cwd.withCString { cwdPtr in
                                config.working_directory = cwdPtr
                                return ghostty_surface_new(app, &config)
                            }
                        case let (nil, cmd?):
                            return cmd.withCString { cmdPtr in
                                config.command = cmdPtr
                                return ghostty_surface_new(app, &config)
                            }
                        case (nil, nil):
                            return ghostty_surface_new(app, &config)
                        }
                    }

                    // Startup input replays a restored tab's previous screen. It
                    // must outlive surface creation, hence the nested scope.
                    guard let initialInput else { return create() }
                    return initialInput.withCString { inputPtr in
                        config.initial_input = inputPtr
                        return create()
                    }
                }
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        stopFollowingWindowKey()
        if let surface {
            ghostty_surface_free(surface)
        }
    }

    // MARK: - Focus

    /// Whether this surface is the tab the user is looking at. SwiftUI sets it;
    /// the view is what acts on it.
    var isActiveTab: Bool = false {
        didSet {
            guard isActiveTab != oldValue else { return }
            claimFocus()
        }
    }

    /// Take the keyboard, if we are the tab on screen and there is a window to
    /// take it from.
    ///
    /// The view claims this for itself, at every moment it could succeed, rather
    /// than SwiftUI firing one shot at it. `updateNSView` runs **before** SwiftUI
    /// puts a newly inserted view in a window — measured, every time — so a
    /// `makeFirstResponder` from there lands on a nil window and does nothing.
    /// Nothing retried it: SwiftUI re-runs `updateNSView` only when the
    /// representable's own inputs change, so no amount of unrelated state churn
    /// (the 10s poll, cwd reports, git lookups) ever healed it. A tab that opened
    /// unfocused stayed unfocused until it was clicked — which is the whole bug,
    /// and why clicking inside it was the workaround.
    ///
    /// And it has to go somewhere: hiding the outgoing tab makes AppKit resign it,
    /// and first responder falls back to the *window*, where keystrokes go nowhere
    /// at all. That is why the symptom is "nothing types", not "it types into the
    /// wrong tab".
    ///
    /// **The claim waits for the end of the commit, and re-asks every condition
    /// when it runs.** Both halves are load-bearing, and both were measured:
    ///
    /// - Deferred, because a claim made *during* a SwiftUI commit can be undone
    ///   before that commit ends. With a sheet up, switching tabs let the
    ///   incoming view win first responder inside `viewDidUnhide` and then lose
    ///   it again in the same pass, when the outgoing view's `updateNSView`
    ///   hid it — leaving the window holding the keyboard, permanently. Plain
    ///   AppKit does not do this to a sibling; it is SwiftUI's own bookkeeping.
    /// - Re-asked, because by the time the block runs this may no longer be the
    ///   tab on screen — and AppKit *accepts* a hidden view as first responder,
    ///   so a stale claim would park the keyboard on an invisible surface.
    ///
    /// `isActiveTab` is not redundant with `!isHidden`: a surface that was never
    /// mounted is not hidden either, and it must not take the keyboard.
    func claimFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard TerminalFocus.shouldClaim(
                isActiveTab: self.isActiveTab,
                isHidden: self.isHidden,
                hasWindow: self.window != nil,
                isAlreadyFirstResponder: self.window?.firstResponder === self
            ) else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if let ic = inputContext { ic.deactivate(); ic.activate() }
        if result { surfaceFocusDidChange(true) }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { surfaceFocusDidChange(false) }
        return result
    }

    /// Tell libghostty whether it has the keyboard.
    ///
    /// Nobody was telling it. libghostty therefore believed every surface was
    /// focused for the app's whole life, so an unfocused tab still drew a solid
    /// cursor and still answered focus reports — a tab that could not be typed
    /// into looked exactly like one that could. Official Ghostty drives this from
    /// the same two responder callbacks (`SurfaceView_AppKit.swift`,
    /// `focusDidChange`).
    private func surfaceFocusDidChange(_ focused: Bool) {
        guard let surface, surfaceFocused != focused else { return }
        surfaceFocused = focused
        ghostty_surface_set_focus(surface, focused)
    }

    /// The responder callbacks alone miss the app going to the background: the
    /// window keeps us as first responder, so `resignFirstResponder` never runs
    /// and the tab on screen draws every vsync behind another app. Official
    /// Ghostty re-derives focus on the same two notifications
    /// (`BaseTerminalController.syncFocusToSurfaceTree`).
    private func followWindowKey() {
        guard let window else { return }
        windowKeyObservers = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
        ].map { name in
            NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main
            ) { [weak self] _ in
                guard let self, let window = self.window else { return }
                self.surfaceFocusDidChange(window.isKeyWindow && window.firstResponder === self)
            }
        } + [
            // Minimized, on another Space, or fully covered: the view's own
            // `isHidden` doesn't change, only the window's occlusion does.
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in self?.syncVisibility() },
        ]
    }

    /// Tell libghostty whether anyone can see this surface. Hidden, it releases
    /// its GPU resources and rebuilds them on the next draw (ghostty#14017).
    /// Independent of focus: a tab on screen behind another app is visible and
    /// unfocused.
    private func syncVisibility() {
        guard let surface else { return }
        let visible = !isHiddenOrHasHiddenAncestor
            && window?.occlusionState.contains(.visible) == true
        guard visible != surfaceVisible else { return }
        surfaceVisible = visible
        // Ghostty's layer redraws itself on every bounds change, on the main
        // thread, past the renderer's visibility check — and that draw rebuilds
        // the swap chain occlusion just released. SwiftUI sizes hidden tabs too,
        // so without this every mount and window resize took the GPU back
        // (11 tabs: 34 IOSurfaces instead of 4). Shown again, occlusion(true)
        // draws at the current size, so nothing is lost while it is off.
        layer?.needsDisplayOnBoundsChange = visible
        ghostty_surface_set_occlusion(surface, visible)
    }

    private func stopFollowingWindowKey() {
        windowKeyObservers.forEach(NotificationCenter.default.removeObserver)
        windowKeyObservers = []
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        stopFollowingWindowKey()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Last, on every path: leaving a window says `false`, and arriving says
        // `true` only after the size is set, so the immediate draw is the right size.
        defer { syncVisibility() }
        followWindowKey()
        // The window this view was waiting for. `updateNSView` could not claim
        // focus before now, so this is where the claim actually lands.
        claimFocus()
        guard let surface, window != nil else { return }

        let fbFrame = convertToBacking(frame)
        let xScale = fbFrame.size.width / frame.size.width
        let yScale = fbFrame.size.height / frame.size.height
        ghostty_surface_set_content_scale(surface, xScale, yScale)
        syncSurfaceSize(frame.size)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        // Becoming the visible tab. AppKit fires this for an ancestor's change
        // too, which is what a tab switch is.
        claimFocus()
        syncVisibility()
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncVisibility()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard surface != nil else { return }
        syncSurfaceSize(newSize)
        inputContext?.invalidateCharacterCoordinates()
    }

    private func syncSurfaceSize(_ size: NSSize) {
        guard let surface else { return }
        let scaled = convertToBacking(size)
        guard Self.reportsSize(scaled) else { return }
        ghostty_surface_set_size(surface, UInt32(scaled.width), UInt32(scaled.height))
    }

    /// A surface with no room has no size to report — it keeps the last one.
    ///
    /// When the main area takes the terminals down and puts them back (passing
    /// through a place with no tabs), SwiftUI sets every detached surface's frame
    /// to 0×0. Passed on, Ghostty clamps the grid to 1×1 and signals the pty, then
    /// signals it again at the real size a moment later. A TUI that redraws the
    /// whole screen (Claude Code) lays itself out for one row in between and comes
    /// back with a blank gap above its prompt. Official Ghostty never sees this:
    /// its size comes from a `GeometryReader`, not from whatever AppKit sets.
    static func reportsSize(_ backing: CGSize) -> Bool {
        backing.width > 0 && backing.height > 0
    }

    // MARK: - Keyboard Input

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, surface != nil else { return false }
        switch routeKeyEquivalent(
            modifiers: event.modifierFlags,
            hasMarkedText: hasMarkedText(),
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode
        ) {
        case .forwardToKeyDown:
            keyDown(with: event)
            return true
        case .letSystemHandle:
            return false
        case .delegateToSuper:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else { return }
        onKeyDown?()

        // Cmd+V: paste from system clipboard (keyCode 9 = V, IME-independent)
        if event.modifierFlags.contains(.command), event.keyCode == 9 {
            // Image paste: save to temp file and paste the path
            if ClipboardImageHandler.hasImage() {
                if let localPath = ClipboardImageHandler.saveImageToTempFile() {
                    if let sshInfo = sshConnectionInfo {
                        // SSH: transfer to remote, then paste remote path
                        ClipboardImageHandler.scpToRemote(localPath: localPath, sshInfo: sshInfo) { [weak self] remotePath in
                            guard let remotePath, let surface = self?.surface else { return }
                            let data = Array(remotePath.utf8)
                            data.withUnsafeBufferPointer { buf in
                                ghostty_surface_text(surface, buf.baseAddress, UInt(buf.count))
                            }
                        }
                    } else {
                        // Local: paste local path directly
                        let data = Array(localPath.utf8)
                        data.withUnsafeBufferPointer { buf in
                            ghostty_surface_text(surface, buf.baseAddress, UInt(buf.count))
                        }
                    }
                }
                return
            }
            // Text paste
            if let str = NSPasteboard.general.string(forType: .string) {
                let data = Array(str.utf8)
                data.withUnsafeBufferPointer { buf in
                    ghostty_surface_text(surface, buf.baseAddress, UInt(buf.count))
                }
            }
            return
        }

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        let markedTextBefore = markedText.length > 0

        // Initialize accumulator — signals we're inside a keyDown for insertText
        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }

        // Let AppKit IME system process the event (Korean, Japanese, etc.)
        interpretKeyEvents([event])

        // Sync preedit state to Ghostty
        syncPreedit(clearIfNeeded: markedTextBefore)

        if let list = keyTextAccumulator, !list.isEmpty {
            // IME produced composed text — send each chunk
            for text in list {
                sendKeyAction(action, event: event, text: text)
            }
        } else {
            // No composed text — send the raw key event
            let text = ghosttyCharacters(for: event)
            sendKeyAction(action, event: event, text: text,
                          composing: markedText.length > 0 || markedTextBefore)
        }
    }

    override func keyUp(with event: NSEvent) {
        guard let surface else { return }
        let key = makeKeyInput(event, action: GHOSTTY_ACTION_RELEASE)
        ghostty_surface_key(surface, key)
    }

    // Suppress system beep for unhandled selectors (Enter, Backspace, etc.)
    // interpretKeyEvents sends doCommand(by:) for action keys; without this
    // override the default NSView implementation plays the alert sound.
    override func doCommand(by selector: Selector) {
        // intentionally empty — key events already sent to Ghostty via keyDown
    }

    override func flagsChanged(with event: NSEvent) {
        guard let surface else { return }
        // Press or release — never assume. Under the kitty keyboard protocol
        // (atuin's TUI turns it on) a bare modifier becomes bytes, and sending
        // PRESS for a release gave TUIs a Shift that never came back up.
        let action: ghostty_input_action_e
        switch modifierKeyAction(keyCode: event.keyCode, flags: event.modifierFlags) {
        case .ignore: return
        case .press: action = GHOSTTY_ACTION_PRESS
        case .release: action = GHOSTTY_ACTION_RELEASE
        }
        if hasMarkedText() { return }
        let key = makeKeyInput(event, action: action)
        ghostty_surface_key(surface, key)
    }

    // MARK: - NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard NSApp.currentEvent != nil else { return }

        let chars: String
        switch string {
        case let v as NSAttributedString: chars = v.string
        case let v as String: chars = v
        default: return
        }

        unmarkText()

        // If inside keyDown, accumulate for batch processing
        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(chars)
            return
        }

        // External IME event — send directly
        guard let surface else { return }
        let data = Array(chars.utf8)
        data.withUnsafeBufferPointer { buf in
            ghostty_surface_text(surface, buf.baseAddress, UInt(buf.count))
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let v as NSAttributedString:
            markedText = NSMutableAttributedString(attributedString: v)
        case let v as String:
            markedText = NSMutableAttributedString(string: v)
        default: break
        }

        // If not inside keyDown, sync preedit immediately (e.g., keyboard layout change)
        if keyTextAccumulator == nil {
            syncPreedit()
        }
    }

    func unmarkText() {
        if markedText.length > 0 {
            markedText.mutableString.setString("")
            syncPreedit()
        }
    }

    func hasMarkedText() -> Bool { markedText.length > 0 }

    func markedRange() -> NSRange {
        guard markedText.length > 0 else { return NSRange() }
        return NSRange(location: 0, length: markedText.length)
    }

    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface, let window else {
            return NSRect(x: frame.origin.x, y: frame.origin.y, width: 0, height: 0)
        }
        var x: Double = 0, y: Double = 0, w: Double = 0, h: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let pointInView = NSPoint(x: x, y: frame.height - y)
        let pointInWindow = convert(pointInView, to: nil)
        let pointOnScreen = window.convertPoint(toScreen: pointInWindow)
        return NSRect(x: pointOnScreen.x, y: pointOnScreen.y - 20, width: 0, height: 20)
    }

    // MARK: - Preedit

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            markedText.string.withCString { ptr in
                let len = markedText.string.utf8.count
                ghostty_surface_preedit(surface, ptr, UInt(len))
            }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    // MARK: - Mouse Input

    override func mouseDown(with event: NSEvent) {
        guard let surface else { return }
        window?.makeFirstResponder(self)
        ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, translateMods(event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        guard let surface else { return }
        ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, translateMods(event.modifierFlags))
    }

    override func mouseMoved(with event: NSEvent) {
        guard let surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, frame.height - point.y, translateMods(event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        let scroll = terminalScroll(
            dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas, momentum: event.momentumPhase
        )
        ghostty_surface_mouse_scroll(surface, scroll.x, scroll.y, scroll.mods)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    // MARK: - Snapshot

    /// The live screen by default — the bottom rows the shell writes to, even
    /// while the user has scrolled up. With `includingScrollbackPages`, the
    /// whole screen from the top of scrollback, trimmed to the screenful plus
    /// that many pages above it.
    func extractSnapshot(includingScrollbackPages pages: Int? = nil) -> TerminalSnapshotViewData {
        guard let surface else {
            return TerminalSnapshotViewData(cols: 0, rows: 0, lines: [])
        }
        let size = ghostty_surface_size(surface)
        // TOP_LEFT/BOTTOM_RIGHT ignore x/y (`embedded.zig` Point.pin).
        let tag = pages == nil ? GHOSTTY_POINT_ACTIVE : GHOSTTY_POINT_SCREEN
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false
        )
        var text = ghostty_text_s()
        let ok = ghostty_surface_read_text(surface, selection, &text)
        guard ok, let cStr = text.text, text.text_len > 0 else {
            return TerminalSnapshotViewData(cols: Int(size.columns), rows: Int(size.rows), lines: [])
        }
        let content = String(cString: cStr)
        ghostty_surface_free_text(surface, &text)
        var lines = content.components(separatedBy: "\n")
        if let pages { lines = Array(lines.suffix(Int(size.rows) * (pages + 1))) }
        return TerminalSnapshotViewData(cols: Int(size.columns), rows: Int(size.rows), lines: lines)
    }

    // MARK: - Helpers

    private func sendKeyAction(_ action: ghostty_input_action_e, event: NSEvent, text: String? = nil, composing: Bool = false) {
        guard let surface else { return }
        var key = makeKeyInput(event, action: action)
        key.composing = composing

        if let text, !text.isEmpty,
           let first = text.utf8.first, first >= 0x20 {
            text.withCString { ptr in
                key.text = ptr
                ghostty_surface_key(surface, key)
            }
        } else {
            ghostty_surface_key(surface, key)
        }
    }

    /// Match official Ghostty: control chars (< 0x20) → original char without Ctrl modifier
    private func ghosttyCharacters(for event: NSEvent) -> String? {
        guard let characters = event.characters else { return nil }
        if characters.count == 1, let scalar = characters.unicodeScalars.first {
            if scalar.value < 0x20 {
                return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control))
            }
            if scalar.value >= 0xF700, scalar.value <= 0xF8FF { return nil }
        }
        return characters
    }

    private func makeKeyInput(_ event: NSEvent, action: ghostty_input_action_e) -> ghostty_input_key_s {
        var key = ghostty_input_key_s()
        key.action = action
        key.mods = translateMods(event.modifierFlags)
        key.consumed_mods = translateMods(event.modifierFlags.subtracting([.control, .command]))
        key.keycode = UInt32(event.keyCode)
        key.text = nil
        key.composing = false
        // unshifted codepoint: character without any modifiers
        if event.type == .keyDown || event.type == .keyUp,
           let chars = event.characters(byApplyingModifiers: []),
           let cp = chars.unicodeScalars.first {
            key.unshifted_codepoint = cp.value
        }
        return key
    }

    private func translateMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var raw: UInt32 = 0
        if flags.contains(.shift) { raw |= UInt32(GHOSTTY_MODS_SHIFT.rawValue) }
        if flags.contains(.control) { raw |= UInt32(GHOSTTY_MODS_CTRL.rawValue) }
        if flags.contains(.option) { raw |= UInt32(GHOSTTY_MODS_ALT.rawValue) }
        if flags.contains(.command) { raw |= UInt32(GHOSTTY_MODS_SUPER.rawValue) }
        return ghostty_input_mods_e(rawValue: raw)
    }
}

private extension Array where Element == String {
    func withCStrings<T>(_ body: ([UnsafePointer<Int8>?]) -> T) -> T {
        func recurse(_ index: Int, _ pointers: [UnsafePointer<Int8>?]) -> T {
            guard index < count else { return body(pointers) }
            return self[index].withCString { pointer in
                recurse(index + 1, pointers + [pointer])
            }
        }

        return recurse(0, [])
    }
}
#endif
