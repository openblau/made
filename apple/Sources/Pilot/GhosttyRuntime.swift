import AppKit
import GhosttyKit
import Synchronization
import UniformTypeIdentifiers

// MARK: - Ghostty App Singleton

/// The user's terminal shell colorway extracted from their Ghostty config
/// (`foreground`, `background`, and the 16 standard/bright ANSI palette slots).
struct GhosttyShellPalette: Equatable, Sendable {
    var foreground: UInt32
    var background: UInt32
    /// 16 ANSI colors: 0..7 standard (black, red, green, yellow, blue, magenta, cyan, white),
    /// 8..15 bright variants.
    var ansi: [UInt32]

    /// Fallback shell colorway (Atom/Ghostty-inspired dark slate with balanced ANSI accents)
    /// used if Ghostty config cannot be loaded.
    static let fallback = GhosttyShellPalette(
        foreground: 0xE6EAF0,
        background: 0x1E2127,
        ansi: [
            0x282C34, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF,
            0x5C6370, 0xF07178, 0xA9DC76, 0xFFD866, 0x78B9FF, 0xD38AEA, 0x67D0DD, 0xE6EAF0,
        ]
    )

    func ansiColor(_ index: Int) -> UInt32 {
        guard ansi.indices.contains(index) else { return Self.fallback.ansi[index % 16] }
        return ansi[index]
    }
}

/// Manages the global Ghostty app instance. One per process.
final class GhosttyRuntime: @unchecked Sendable {
    /// Policy seam governing privileged host interactions (clipboard read/write)
    /// for remote untrusted Drone terminal surfaces. Consumed by `PilotDevicePolicy`
    /// in DRONE-REX-25 for MDM gating.
    protocol RemoteSurfacePolicy: Sendable {
        func allowsRemoteClipboardRead(surfaceID: UInt) -> Bool
        func allowsRemoteClipboardWrite(surfaceID: UInt, byteCount: Int) -> Bool
    }

    struct DefaultRemoteSurfacePolicy: RemoteSurfacePolicy {
        let allowsClipboardRead: Bool
        let allowsClipboardWrite: Bool

        init(
            allowsClipboardRead: Bool = false,
            allowsClipboardWrite: Bool = false
        ) {
            self.allowsClipboardRead = allowsClipboardRead
            self.allowsClipboardWrite = allowsClipboardWrite
        }

        func allowsRemoteClipboardRead(surfaceID: UInt) -> Bool {
            allowsClipboardRead && DevicePolicy.load(.pilot).allows("allow_remote_clipboard")
        }

        func allowsRemoteClipboardWrite(surfaceID: UInt, byteCount: Int) -> Bool {
            allowsClipboardWrite && byteCount <= GhosttyRuntime.maxRemoteClipboardWriteBytes && DevicePolicy.load(.pilot).allows("allow_remote_clipboard")
        }
    }

    struct PreparedClipboardWrite: Sendable {
        let text: String
        let isRemoteUntrusted: Bool
    }

    static let maxRemoteClipboardWriteBytes = 48 * 1_024

    struct SurfaceHandlers: Sendable {
        let isRemoteUntrusted: Bool
        let remoteSurfacePolicy: (any RemoteSurfacePolicy)?
        let onNeedsDisplay: @Sendable () -> Void
        let onWorkingDirectoryDidChange: @Sendable (String) -> Void
        let onProgramStatus: @Sendable (DroneProgramStatus.State?, Int?) -> Void
        let onBellDidRing: @Sendable () -> Void
        let onMouseShapeDidChange: @Sendable (ghostty_action_mouse_shape_e) -> Void
        let onMouseOverLinkDidChange: @Sendable (String?) -> Void
        let onOpenURL: @Sendable (String, ghostty_action_open_url_kind_e) -> Void

        init(
            isRemoteUntrusted: Bool = false,
            remoteSurfacePolicy: (any RemoteSurfacePolicy)? = nil,
            onProgramStatus: @escaping @Sendable (DroneProgramStatus.State?, Int?) -> Void = { _, _ in },
            onNeedsDisplay: @escaping @Sendable () -> Void,
            onWorkingDirectoryDidChange: @escaping @Sendable (String) -> Void,
            onBellDidRing: @escaping @Sendable () -> Void,
            onMouseShapeDidChange: @escaping @Sendable (ghostty_action_mouse_shape_e) -> Void,
            onMouseOverLinkDidChange: @escaping @Sendable (String?) -> Void,
            onOpenURL: @escaping @Sendable (String, ghostty_action_open_url_kind_e) -> Void
        ) {
            self.isRemoteUntrusted = isRemoteUntrusted
            self.remoteSurfacePolicy = remoteSurfacePolicy
            self.onNeedsDisplay = onNeedsDisplay
            self.onWorkingDirectoryDidChange = onWorkingDirectoryDidChange
            self.onProgramStatus = onProgramStatus
            self.onBellDidRing = onBellDidRing
            self.onMouseShapeDidChange = onMouseShapeDidChange
            self.onMouseOverLinkDidChange = onMouseOverLinkDidChange
            self.onOpenURL = onOpenURL
        }
    }

    private static let libraryInitialized = Mutex(false)
    private static let cachedShellPalette = Mutex<(loaded: Bool, value: GhosttyShellPalette?)>((false, nil))
    private static let initializedState = Mutex(false)
    private static let pendingZoomFactor = Mutex<Double>(1.0)
    static var isInitialized: Bool { initializedState.withLock { $0 } }

    /// Lazily reads the user's Ghostty shell colorway from their default Ghostty
    /// config files without initializing the Metal renderer or Ghostty app loop.
    static var shellPalette: GhosttyShellPalette? {
        if let cached = cachedShellPalette.withLock({ $0.loaded ? $0.value : nil }) {
            return cached
        }
        let alreadyLoaded = cachedShellPalette.withLock { $0.loaded }
        if alreadyLoaded { return nil }
        let loaded = loadUserShellPalette()
        cachedShellPalette.withLock { $0 = (true, loaded) }
        return loaded
    }

    static func ensureLibraryInitialized() {
        let shouldInit = libraryInitialized.withLock { initialized in
            if initialized { return false }
            initialized = true
            return true
        }
        if shouldInit {
            ghostty_init(0, nil)
        }
    }

    static func updateUserZoomFactorIfInitialized(_ factor: Double) {
        pendingZoomFactor.withLock { $0 = factor }
        if isInitialized {
            shared.userZoomFactor = factor
        }
    }
    static let shared = GhosttyRuntime()
    // Ghostty still needs logical background/foreground colors for terminal
    // queries, selection and ANSI contrast. Only its default background is
    // transparent. Explicit cell fills (editors, diffs) remain intact. The
    // backing pane supplies both the material and its accessibility fallback.
    static func terminalOverrideConfig(dark: Bool) -> String {
        // Ghostty's contrast shader sees black behind transparent pixels.
        // Supply readable ANSI text colors for a light pane directly.
        let lightPalette = [
            "20242c", "ac2635", "176033", "775106", "134da0", "823997", "006069", "f3f5fa",
            "4e5664", "bb3141", "117042", "8a5700", "125bb6", "913da5", "006c73", "ffffff",
        ]
        let colors = lightPalette.enumerated().map { "palette = \($0.offset)=#\($0.element)" }
        return """
        background = \(dark ? "#24262a" : "#f4f6fa")
        foreground = \(dark ? "#ebeef3" : "#1b2029")
        background-opacity = 0
        background-opacity-cells = false
        minimum-contrast = \(dark ? "4.5" : "1")
        \(dark ? "" : colors.joined(separator: "\n"))
        macos-option-as-alt = true
        mouse-scroll-multiplier = precision:1,discrete:1
        mouse-shift-capture = never
        link-url = true
        link-previews = true
        clipboard-read = deny
        clipboard-write = ask
        """
    }
    let initialDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    private static let defaultTerminalFontSizePoints: CGFloat = 13.0
    private static let nativeDisplayModeFlag: UInt32 = 0x02000000
    private static let displaySizeCache = Mutex<[CGDirectDisplayID: CGSize]>([:])

    private(set) var app: ghostty_app_t?
    private(set) var remoteApp: ghostty_app_t?
    private var helperDirectory: URL?
    private var baseConfig: ghostty_config_t?
    private struct StyleKey: Hashable { let tenths: Int; let dark: Bool }
    private var styleConfigs: [StyleKey: ghostty_config_t] = [:]
    private(set) var baseFontSizePoints: CGFloat = 13.0
    private let surfaceHandlers = Mutex<[UInt: SurfaceHandlers]>([:])
    private let remoteSurfacePolicyStorage = Mutex<any RemoteSurfacePolicy>(DefaultRemoteSurfacePolicy())

    var remoteSurfacePolicy: any RemoteSurfacePolicy {
        get { remoteSurfacePolicyStorage.withLock { $0 } }
        set { remoteSurfacePolicyStorage.withLock { $0 = newValue } }
    }

    /// IDE-wide zoom factor (driven by ⌘+/⌘-/⌘0). Multiplied into
    /// `terminalFontSize` on top of the screen-density scale. Setting
    /// it broadcasts a notification so live `GhosttyMetalView`s
    /// re-apply their font size without restart.
    var userZoomFactor: Double = 1.0 {
        didSet {
            guard userZoomFactor != oldValue else { return }
            NotificationCenter.default.post(name: .ghosttyUserZoomDidChange, object: nil)
        }
    }

    private init() {
        Self.initializedState.withLock { $0 = true }
        self.userZoomFactor = Self.pendingZoomFactor.withLock { $0 }
        // Initialize the Ghostty library
        Self.ensureLibraryInitialized()

        // Keep a pristine copy for appearance and zoom changes. Cloning a
        // light override would carry its ANSI colors over into dark mode.
        guard let base = ghostty_config_new() else { return }
        ghostty_config_load_default_files(base)
        baseConfig = base
        guard let cfg = ghostty_config_clone(base) else { return }
        defer { ghostty_config_free(cfg) }

        let bgConfigPath = Self.writeOverrideConfig(
            named: "ghostty-bg-\(UUID().uuidString)", content: Self.terminalOverrideConfig(dark: initialDark)
        )
        if let bgConfigPath {
            bgConfigPath.withCString { path in
                ghostty_config_load_file(cfg, path)
            }
        }

        ghostty_config_finalize(cfg)
        self.baseFontSizePoints = Self.resolvedBaseFontSize(from: cfg)

        // Clean up temp file
        if let bgConfigPath {
            try? FileManager.default.removeItem(atPath: bgConfigPath)
        }

        // Create the runtime config with C callbacks
        var runtime_cfg = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: true,
            wakeup_cb: { _ in
                DispatchQueue.main.async {
                    GhosttyRuntime.shared.tick()
                }
            },
            action_cb: { app, target, action in
                return GhosttyRuntime.handleAction(app, target: target, action: action)
            },
            read_clipboard_cb: { userdata, loc, state in
                return GhosttyRuntime.readClipboard(userdata, location: loc, state: state)
            },
            confirm_read_clipboard_cb: { userdata, str, state, request in
                GhosttyRuntime.confirmReadClipboard(
                    userdata,
                    string: str,
                    state: state,
                    request: request
                )
            },
            write_clipboard_cb: { userdata, loc, content, len, confirm in
                GhosttyRuntime.writeClipboard(
                    userdata,
                    location: loc,
                    content: content,
                    len: len,
                    confirm: confirm
                )
            },
            close_surface_cb: { _, _ in }
        )

        // Stock GhosttyKit treats surface.command as a shell command. Use an app
        // configured for direct argv execution and pass the socket per surface.
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PilotRemotePTYHelper")
        if FileManager.default.isExecutableFile(atPath: helper.path), let remoteConfig = ghostty_config_clone(base) {
            defer { ghostty_config_free(remoteConfig) }
            var template = Array("/tmp/pilot-ghostty.XXXXXX".utf8CString)
            if let folder = mkdtemp(&template) {
                let directory = URL(fileURLWithPath: String(cString: folder), isDirectory: true)
                helperDirectory = directory
                let executable = directory.appendingPathComponent("pty")
                let configFile = directory.appendingPathComponent("config")
                let overrides = Self.terminalOverrideConfig(dark: initialDark)
                    + "\ncommand = direct:" + executable.path + "\ninitial-command = direct:" + executable.path + "\nshell-integration = none\n"
                if symlink(helper.path, executable.path) == 0, (try? Data(overrides.utf8).write(to: configFile)) != nil {
                    configFile.path.withCString { ghostty_config_load_file(remoteConfig, $0) }
                    ghostty_config_finalize(remoteConfig)
                    remoteApp = ghostty_app_new(&runtime_cfg, remoteConfig)
                }
            }
        }
        guard let ghosttyApp = ghostty_app_new(&runtime_cfg, cfg) else { return }
        self.app = ghosttyApp

        // Track app focus for cursor blink, etc.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let app = self?.app else { return }
            ghostty_app_set_focus(app, true)
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let app = self?.app else { return }
            ghostty_app_set_focus(app, false)
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            Self.displaySizeCache.withLock { $0.removeAll(keepingCapacity: true) }
        }
    }

    func registerSurface(_ surfaceID: UInt, handlers: SurfaceHandlers) {
        surfaceHandlers.withLock { $0[surfaceID] = handlers }
    }

    func unregisterSurface(_ surfaceID: UInt) {
        surfaceHandlers.withLock { _ = $0.removeValue(forKey: surfaceID) }
    }

    private func surfaceHandler(for surfaceID: UInt) -> SurfaceHandlers? {
        surfaceHandlers.withLock { $0[surfaceID] }
    }

    private func effectiveRemotePolicy(for handler: SurfaceHandlers) -> any RemoteSurfacePolicy {
        handler.remoteSurfacePolicy ?? remoteSurfacePolicyStorage.withLock { $0 }
    }

    func allowsClipboardRead(surfaceID: UInt) -> Bool {
        guard let handler = surfaceHandler(for: surfaceID) else {
            return false
        }
        guard handler.isRemoteUntrusted else {
            return true
        }
        return effectiveRemotePolicy(for: handler).allowsRemoteClipboardRead(surfaceID: surfaceID)
    }

    func prepareClipboardWrite(
        surfaceID: UInt,
        dataPointer: UnsafePointer<CChar>
    ) -> PreparedClipboardWrite? {
        guard let handler = surfaceHandler(for: surfaceID) else {
            return nil
        }
        if handler.isRemoteUntrusted {
            let maxBytes = Self.maxRemoteClipboardWriteBytes
            let byteCount = strnlen(dataPointer, maxBytes + 1)
            guard byteCount <= maxBytes else {
                return nil
            }
            let policy = effectiveRemotePolicy(for: handler)
            guard policy.allowsRemoteClipboardWrite(surfaceID: surfaceID, byteCount: byteCount) else {
                return nil
            }
            let text = dataPointer.withMemoryRebound(to: UInt8.self, capacity: byteCount) { bytes in
                String(decoding: UnsafeBufferPointer(start: bytes, count: byteCount), as: UTF8.self)
            }
            return PreparedClipboardWrite(text: text, isRemoteUntrusted: true)
        }
        return PreparedClipboardWrite(text: String(cString: dataPointer), isRemoteUntrusted: false)
    }

    @MainActor
    static func isRemoteSurfaceFocused(
        _ view: GhosttyMetalView,
        isAppActive: Bool? = nil
    ) -> Bool {
        let appActive = isAppActive ?? NSApp.isActive
        return appActive && view.window?.firstResponder === view
    }

    @MainActor
    @discardableResult
    func deliverClipboardWriteOnMainActor(
        text: String,
        location: ghostty_clipboard_e,
        isRemoteUntrusted: Bool,
        view: GhosttyMetalView,
        isAppActive: Bool? = nil,
        pasteboardOverride: NSPasteboard? = nil
    ) -> Bool {
        if isRemoteUntrusted {
            guard text.utf8.count <= Self.maxRemoteClipboardWriteBytes else { return false }
            guard Self.isRemoteSurfaceFocused(view, isAppActive: isAppActive) else { return false }
        }
        let pb = pasteboardOverride ?? Self.pasteboard(for: location)
        pb.clearContents()
        pb.setString(text, forType: .string)
        return true
    }

    func tick() {
        guard let app else { return }
        ghostty_app_tick(app)
        if let remoteApp { ghostty_app_tick(remoteApp) }
    }

    func terminalFontSize(for screen: NSScreen?) -> CGFloat {
        baseFontSizePoints * Self.displayModeFontScale(for: screen) * userZoomFactor
    }

    func updatedConfig(fontSize: CGFloat, dark: Bool) -> ghostty_config_t? {
        let key = StyleKey(tenths: Int((fontSize * 10).rounded()), dark: dark)
        if let cached = styleConfigs[key] { return cached }
        guard let baseConfig, let updatedConfig = ghostty_config_clone(baseConfig) else { return nil }

        let size = String(format: "%.2f", fontSize)
        guard let overridePath = Self.writeOverrideConfig(
            named: "ghostty-surface-\(UUID().uuidString)",
            content: Self.terminalOverrideConfig(dark: dark) + "\nfont-size = \(size)\n"
        ) else {
            ghostty_config_free(updatedConfig)
            return nil
        }
        defer { try? FileManager.default.removeItem(atPath: overridePath) }
        overridePath.withCString { ghostty_config_load_file(updatedConfig, $0) }
        ghostty_config_finalize(updatedConfig)
        if styleConfigs.count >= 64, let old = styleConfigs.keys.first, let evicted = styleConfigs.removeValue(forKey: old) { ghostty_config_free(evicted) }
        styleConfigs[key] = updatedConfig
        return updatedConfig
    }

    @MainActor
    private static func pasteboard(for location: ghostty_clipboard_e) -> NSPasteboard {
        if location == GHOSTTY_CLIPBOARD_SELECTION {
            return NSPasteboard(name: NSPasteboard.Name("com.mitchellh.ghostty.selection"))
        }
        return .general
    }

    static func readClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        state: UnsafeMutableRawPointer?
    ) -> Bool {
        guard let view = metalView(from: userdata),
              let surface = view.callbackSurface else {
            return false
        }
        let surfaceID = UInt(bitPattern: surface)
        guard GhosttyRuntime.shared.allowsClipboardRead(surfaceID: surfaceID) else {
            return false
        }
        let stateBits = state.map { UInt(bitPattern: $0) }
        DispatchQueue.main.async { [weak view] in
            MainActor.assumeIsolated {
                guard let view,
                      let liveSurface = view.surface,
                      UInt(bitPattern: liveSurface) == surfaceID else {
                    return
                }
                let pasteString = pasteboard(for: location).string(forType: .string) ?? ""
                let statePtr = stateBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
                completeClipboardRequest(surface: liveSurface, string: pasteString, state: statePtr)
            }
        }
        return true
    }

    static func confirmReadClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        string: UnsafePointer<CChar>?,
        state: UnsafeMutableRawPointer?,
        request: ghostty_clipboard_request_e
    ) {
        guard request == GHOSTTY_CLIPBOARD_REQUEST_PASTE else { return }
        guard let view = metalView(from: userdata),
              let surface = view.callbackSurface,
              let string else {
            return
        }
        let surfaceID = UInt(bitPattern: surface)
        guard GhosttyRuntime.shared.allowsClipboardRead(surfaceID: surfaceID) else {
            return
        }
        let pasteString = String(cString: string)
        let stateBits = state.map { UInt(bitPattern: $0) }
        DispatchQueue.main.async { [weak view] in
            MainActor.assumeIsolated {
                guard let view,
                      let liveSurface = view.surface,
                      UInt(bitPattern: liveSurface) == surfaceID else {
                    return
                }
                let statePtr = stateBits.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }
                completeClipboardRequest(surface: liveSurface, string: pasteString, state: statePtr, confirmed: true)
            }
        }
    }

    static func writeClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        content: UnsafePointer<ghostty_clipboard_content_s>?,
        len: Int,
        confirm: Bool
    ) {
        _ = confirm
        guard let content, len > 0 else { return }
        guard let view = metalView(from: userdata),
              let surface = view.callbackSurface else {
            return
        }
        let surfaceID = UInt(bitPattern: surface)
        guard let dataPtr = selectPlainTextClipboardPointer(content: content, count: len) else {
            return
        }
        guard let payload = GhosttyRuntime.shared.prepareClipboardWrite(
            surfaceID: surfaceID,
            dataPointer: dataPtr
        ) else {
            return
        }
        DispatchQueue.main.async { [weak view] in
            MainActor.assumeIsolated {
                guard let view,
                      let liveSurface = view.surface,
                      UInt(bitPattern: liveSurface) == surfaceID else {
                    return
                }
                GhosttyRuntime.shared.deliverClipboardWriteOnMainActor(
                    text: payload.text,
                    location: location,
                    isRemoteUntrusted: payload.isRemoteUntrusted,
                    view: view
                )
            }
        }
    }

    private static func selectPlainTextClipboardPointer(
        content: UnsafePointer<ghostty_clipboard_content_s>,
        count: Int
    ) -> UnsafePointer<CChar>? {
        let items = UnsafeBufferPointer(start: content, count: count)
        for item in items {
            guard let mimePtr = item.mime, let dataPtr = item.data else { continue }
            let mime = String(cString: mimePtr).lowercased()
            if mime == "text/plain" || mime.hasPrefix("text/plain;") {
                return dataPtr
            }
        }
        return items.first?.data
    }

    @MainActor
    private static func completeClipboardRequest(
        surface: ghostty_surface_t,
        string: String,
        state: UnsafeMutableRawPointer?,
        confirmed: Bool = false
    ) {
        string.withCString { cString in
            ghostty_surface_complete_clipboard_request(surface, cString, state, confirmed)
        }
    }

    private static func metalView(from userdata: UnsafeMutableRawPointer?) -> GhosttyMetalView? {
        guard let userdata else { return nil }
        return Unmanaged<GhosttyMetalView>.fromOpaque(userdata).takeUnretainedValue()
    }

    static func handleAction(_ app: ghostty_app_t?, target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_RENDER:
            let surfaceID = UInt(bitPattern: target.target.surface)
            if let handler = GhosttyRuntime.shared.surfaceHandler(for: surfaceID) {
                handler.onNeedsDisplay()
            }
            return true
        case GHOSTTY_ACTION_PWD:
            guard target.tag == GHOSTTY_TARGET_SURFACE else { return true }
            guard let pwd = action.action.pwd.pwd else { return true }
            let surfaceID = UInt(bitPattern: target.target.surface)
            if let handler = GhosttyRuntime.shared.surfaceHandler(for: surfaceID) {
                guard !handler.isRemoteUntrusted else { return true }
                handler.onWorkingDirectoryDidChange(String(cString: pwd))
            }
            return true
        case GHOSTTY_ACTION_PROGRESS_REPORT, GHOSTTY_ACTION_COMMAND_FINISHED:
            guard target.tag == GHOSTTY_TARGET_SURFACE,
                  let handler = shared.surfaceHandler(for: UInt(bitPattern: target.target.surface)),
                  !handler.isRemoteUntrusted else { return true }
            if action.tag == GHOSTTY_ACTION_COMMAND_FINISHED {
                let code = action.action.command_finished.exit_code
                handler.onProgramStatus(code < 0 ? nil : (code == 0 ? .done : .error), nil)
            } else {
                let report = action.action.progress_report
                let state: DroneProgramStatus.State?
                switch report.state {
                case GHOSTTY_PROGRESS_STATE_SET, GHOSTTY_PROGRESS_STATE_INDETERMINATE: state = .working
                case GHOSTTY_PROGRESS_STATE_ERROR: state = .error
                case GHOSTTY_PROGRESS_STATE_PAUSE: state = .blocked
                default: state = nil
                }
                handler.onProgramStatus(state, (0...100).contains(report.progress) ? Int(report.progress) : nil)
            }
            return true
        case GHOSTTY_ACTION_RING_BELL:
            guard target.tag == GHOSTTY_TARGET_SURFACE else { return true }
            let surfaceID = UInt(bitPattern: target.target.surface)
            if let handler = GhosttyRuntime.shared.surfaceHandler(for: surfaceID) {
                handler.onBellDidRing()
            }
            return true
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            guard target.tag == GHOSTTY_TARGET_SURFACE else { return true }
            let surfaceID = UInt(bitPattern: target.target.surface)
            if let handler = GhosttyRuntime.shared.surfaceHandler(for: surfaceID) {
                handler.onMouseShapeDidChange(action.action.mouse_shape)
            }
            return true
        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            guard target.tag == GHOSTTY_TARGET_SURFACE else { return true }
            let surfaceID = UInt(bitPattern: target.target.surface)
            let url = decodeUTF8(
                pointer: action.action.mouse_over_link.url,
                length: Int(action.action.mouse_over_link.len)
            )
            if let handler = GhosttyRuntime.shared.surfaceHandler(for: surfaceID) {
                handler.onMouseOverLinkDidChange(url)
            }
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            let openURL = action.action.open_url
            guard let rawURL = decodeUTF8(pointer: openURL.url, length: Int(openURL.len)) else {
                return false
            }
            let kind = openURL.kind
            if target.tag == GHOSTTY_TARGET_SURFACE {
                let surfaceID = UInt(bitPattern: target.target.surface)
                if let handler = GhosttyRuntime.shared.surfaceHandler(for: surfaceID) {
                    handler.onOpenURL(rawURL, kind)
                    return true
                }
                return false
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = GhosttyTerminalLinkOpener.open(
                        rawURL,
                        kind: kind,
                        workingDirectory: nil,
                        restrictToWebSchemes: true
                    )
                }
            } else {
                DispatchQueue.main.async {
                    _ = GhosttyTerminalLinkOpener.open(
                        rawURL,
                        kind: kind,
                        workingDirectory: nil,
                        restrictToWebSchemes: true
                    )
                }
            }
            return true
        case GHOSTTY_ACTION_SET_TITLE, GHOSTTY_ACTION_CELL_SIZE,
             GHOSTTY_ACTION_MOUSE_VISIBILITY,
             GHOSTTY_ACTION_RENDERER_HEALTH,
             GHOSTTY_ACTION_SCROLLBAR, GHOSTTY_ACTION_COLOR_CHANGE,
             GHOSTTY_ACTION_CONFIG_CHANGE:
            return true
        default:
            return false
        }
    }

    /// Ghostty's `open_url` and `mouse_over_link` slices carry explicit byte
    /// lengths and are not guaranteed to be NUL-terminated. Copy them
    /// synchronously before returning from `action_cb`.
    private static func decodeUTF8(pointer: UnsafePointer<CChar>?, length: Int) -> String? {
        guard let pointer, length > 0 else { return nil }
        return pointer.withMemoryRebound(to: UInt8.self, capacity: length) { bytes in
            String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
        }
    }

    private static func writeOverrideConfig(named name: String, content: String) -> String? {
        let path = NSTemporaryDirectory() + "\(name).conf"
        do {
            try content.write(toFile: path, atomically: true, encoding: .utf8)
            return path
        } catch {
            return nil
        }
    }

    private static func loadUserShellPalette() -> GhosttyShellPalette? {
        ensureLibraryInitialized()
        guard let cfg = ghostty_config_new() else { return nil }
        defer { ghostty_config_free(cfg) }
        ghostty_config_load_default_files(cfg)
        ghostty_config_finalize(cfg)
        return extractShellPalette(from: cfg)
    }

    private static func extractShellPalette(from config: ghostty_config_t) -> GhosttyShellPalette? {
        guard let foreground = colorValue(from: config, key: "foreground"),
              let background = colorValue(from: config, key: "background") else {
            return nil
        }
        var palette = ghostty_config_palette_s()
        let paletteKey = "palette"
        let hasPalette = paletteKey.withCString { key in
            ghostty_config_get(config, &palette, key, UInt(paletteKey.utf8.count))
        }
        guard hasPalette else { return nil }
        var ansi: [UInt32] = []
        ansi.reserveCapacity(16)
        withUnsafeBytes(of: &palette.colors) { raw in
            let colors = raw.bindMemory(to: ghostty_config_color_s.self)
            for index in 0..<min(16, colors.count) {
                ansi.append(hex(colors[index]))
            }
        }
        guard ansi.count == 16 else { return nil }
        return GhosttyShellPalette(foreground: foreground, background: background, ansi: ansi)
    }

    private static func colorValue(from config: ghostty_config_t, key: String) -> UInt32? {
        var color = ghostty_config_color_s(r: 0, g: 0, b: 0)
        let ok = key.withCString { pointer in
            ghostty_config_get(config, &color, pointer, UInt(key.utf8.count))
        }
        return ok ? hex(color) : nil
    }

    private static func hex(_ color: ghostty_config_color_s) -> UInt32 {
        (UInt32(color.r) << 16) | (UInt32(color.g) << 8) | UInt32(color.b)
    }

    private static func resolvedBaseFontSize(from config: ghostty_config_t) -> CGFloat {
        let key = "font-size"
        var value = Float(defaultTerminalFontSizePoints)
        guard ghostty_config_get(config, &value, key, UInt(key.count)), value > 0 else {
            return defaultTerminalFontSizePoints
        }
        return CGFloat(value)
    }

    private static func displayModeFontScale(for screen: NSScreen?) -> CGFloat {
        guard let screen, screen.backingScaleFactor > 1.0 else {
            return 1.0
        }
        guard let nativeLogicalSize = nativeLogicalDisplaySize(for: screen) else {
            return 1.0
        }
        guard nativeLogicalSize.width > 0, nativeLogicalSize.height > 0 else {
            return 1.0
        }

        let widthScale = screen.frame.width / nativeLogicalSize.width
        let heightScale = screen.frame.height / nativeLogicalSize.height
        return max(1.0, min(max(widthScale, heightScale), 1.35))
    }

    private static func nativeLogicalDisplaySize(for screen: NSScreen) -> CGSize? {
        guard let displayID = displayID(for: screen) else { return nil }
        if let cached = displaySizeCache.withLock({ $0[displayID] }) {
            return cached
        }

        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              !modes.isEmpty else {
            return nil
        }

        let resolved: CGSize
        let nativeModes = modes.filter { ($0.ioFlags & nativeDisplayModeFlag) != 0 }
        if let smallestNativeMode = nativeModes.min(by: { pointArea(of: $0) < pointArea(of: $1) }) {
            resolved = pointSize(for: smallestNativeMode)
        } else {
            let backingScale = max(screen.backingScaleFactor, 1.0)
            let pixelWidth = CGFloat(CGDisplayPixelsWide(displayID))
            let pixelHeight = CGFloat(CGDisplayPixelsHigh(displayID))
            guard pixelWidth > 0, pixelHeight > 0 else { return nil }
            resolved = CGSize(width: pixelWidth / backingScale, height: pixelHeight / backingScale)
        }
        displaySizeCache.withLock { $0[displayID] = resolved }
        return resolved
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(screenNumber.uint32Value)
    }

    private static func pointSize(for mode: CGDisplayMode) -> CGSize {
        CGSize(width: CGFloat(mode.width), height: CGFloat(mode.height))
    }

    private static func pointArea(of mode: CGDisplayMode) -> CGFloat {
        CGFloat(mode.width) * CGFloat(mode.height)
    }

    deinit {
        if let remoteApp { ghostty_app_free(remoteApp) }
        if let helperDirectory { try? FileManager.default.removeItem(at: helperDirectory) }
        for cached in styleConfigs.values { ghostty_config_free(cached) }
        if let app { ghostty_app_free(app) }
        if let baseConfig { ghostty_config_free(baseConfig) }
    }
}

// MARK: - Terminal Links & Cursors

enum GhosttyTerminalLinkPolicy {
    /// Modifiers Ghostty requires to resolve/open a link under the pointer.
    /// Pilot's local tmux panes enable `mouse on` with `mouse-shift-capture = never`,
    /// so Ghostty needs `SHIFT` to bypass application mouse capture and strips
    /// `SHIFT` before checking for `SUPER`.
    static func linkProbeModifiers(isMouseCaptured: Bool) -> ghostty_input_mods_e {
        if isMouseCaptured {
            return ghostty_input_mods_e(rawValue: GHOSTTY_MODS_SUPER.rawValue | GHOSTTY_MODS_SHIFT.rawValue)
        }
        return GHOSTTY_MODS_SUPER
    }

    /// Plain hover and ⌘-hover highlight links and show a pointing-hand cursor.
    /// Holding Shift, Control, or Option (or dragging with a button pressed)
    /// keeps normal terminal selection and mouse reporting behavior.
    static func shouldProbeLinkOnHover(
        modifierFlags: NSEvent.ModifierFlags,
        pressedMouseButtons: Int
    ) -> Bool {
        guard pressedMouseButtons == 0 else { return false }
        return modifierFlags.isDisjoint(with: [.shift, .control, .option])
    }

    /// Single non-dragged clicks open links with no modifiers, ⌘, or ⇧⌘.
    /// Plain ⇧-click (without ⌘), Control/Option clicks, drags, and multi-clicks
    /// stay reserved for text selection and terminal mouse events.
    static func shouldAttemptLinkClick(
        clickCount: Int,
        dragDistance: Double,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard clickCount == 1,
              dragDistance < GhosttyCapturedMouseSelectionPolicy.dragThreshold else {
            return false
        }
        guard modifierFlags.isDisjoint(with: [.control, .option]) else {
            return false
        }
        if modifierFlags.contains(.shift) && !modifierFlags.contains(.command) {
            return false
        }
        return true
    }
}

enum GhosttyTerminalLinkOpener {
    private static let blockedSchemes: Set<String> = ["javascript", "data", "vbscript"]
    private static let allowedWebSchemes: Set<String> = ["http", "https"]

    /// Resolves a raw terminal link target (OSC 8 URI, matched plain URL, or
    /// local file path) into a safe URL suitable for `NSWorkspace.shared.open`.
    /// When `restrictToWebSchemes` is `true` (remote untrusted surfaces), only
    /// `https` and `http` URLs with non-empty hosts and no embedded credentials
    /// or BiDi spoofing characters are allowed.
    static func resolveURL(
        from raw: String,
        workingDirectory: String?,
        localHostName: String = ProcessInfo.processInfo.hostName,
        restrictToWebSchemes: Bool = false,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if restrictToWebSchemes {
            return resolveStrictWebURL(trimmed)
        }

        if let scheme = leadingScheme(in: trimmed) {
            if blockedSchemes.contains(scheme) { return nil }
            if scheme == "file" {
                return resolveFileURI(trimmed, localHostName: localHostName, fileExists: fileExists)
            }
            return resolveExternalURI(trimmed)
        }

        return resolveLocalPath(trimmed, workingDirectory: workingDirectory, fileExists: fileExists)
    }

    private static func resolveStrictWebURL(_ trimmed: String) -> URL? {
        guard let scheme = leadingScheme(in: trimmed),
              allowedWebSchemes.contains(scheme) else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return nil }
            if DroneTerminalOutputSanitizer.isBiDiFormattingScalar(scalar) { return nil }
        }
        let afterScheme = trimmed.dropFirst(scheme.count + 1)
        guard afterScheme.hasPrefix("//") else { return nil }
        let authority = afterScheme.dropFirst(2).prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains("\\") else {
            return nil
        }

        guard let components = URLComponents(string: trimmed)
            ?? URL(string: trimmed, encodingInvalidCharacters: true).flatMap({
                URLComponents(url: $0, resolvingAgainstBaseURL: false)
            }) else {
            return nil
        }
        guard let resolvedScheme = components.scheme?.lowercased(),
              allowedWebSchemes.contains(resolvedScheme),
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty,
              !host.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        guard let url = components.url,
              let finalScheme = url.scheme?.lowercased(),
              allowedWebSchemes.contains(finalScheme),
              let finalHost = url.host,
              !finalHost.isEmpty else {
            return nil
        }
        return url
    }

    @MainActor
    @discardableResult
    static func open(
        _ raw: String,
        kind: ghostty_action_open_url_kind_e,
        workingDirectory: String?,
        restrictToWebSchemes: Bool = false
    ) -> Bool {
        guard let url = resolveURL(
            from: raw,
            workingDirectory: workingDirectory,
            restrictToWebSchemes: restrictToWebSchemes
        ) else {
            return false
        }
        return openResolvedURL(url, kind: kind)
    }

    @MainActor
    @discardableResult
    static func openResolvedURL(_ url: URL, kind: ghostty_action_open_url_kind_e) -> Bool {
        let workspace = NSWorkspace.shared
        if url.isFileURL,
           kind == GHOSTTY_ACTION_OPEN_URL_KIND_TEXT,
           workspace.urlForApplication(toOpen: url) == nil,
           let textApp = workspace.urlForApplication(toOpen: .plainText) {
            workspace.open([url], withApplicationAt: textApp, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        if workspace.open(url) {
            return true
        }
        var isDirectory = ObjCBool(false)
        if url.isFileURL,
           FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
           !isDirectory.boolValue,
           let textApp = workspace.urlForApplication(toOpen: .plainText) {
            workspace.open([url], withApplicationAt: textApp, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        return false
    }

    private static func leadingScheme(in value: String) -> String? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let candidate = value[..<colon]
        guard candidate.count >= 2,
              let first = candidate.unicodeScalars.first,
              (first >= "A" && first <= "Z") || (first >= "a" && first <= "z") else {
            return nil
        }
        for scalar in candidate.unicodeScalars.dropFirst() {
            let valid = (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "+" || scalar == "-" || scalar == "."
            if !valid { return nil }
        }
        let remainder = value[value.index(after: colon)...]
        // Distinguish bare `Filename:42` / `Filename:42:10` references from
        // opaque URI schemes such as `mailto:user@example.com`.
        if !remainder.hasPrefix("//"), isLineColumnSuffix(remainder) {
            return nil
        }
        return candidate.lowercased()
    }

    private static func isLineColumnSuffix(_ value: Substring) -> Bool {
        guard !value.isEmpty else { return false }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }

    private static func resolveFileURI(
        _ raw: String,
        localHostName: String,
        fileExists: (String) -> Bool
    ) -> URL? {
        if let components = URLComponents(string: raw),
           components.scheme?.lowercased() == "file" {
            let host = components.host ?? ""
            let decodedPath = components.path
            guard isAllowedLocalFileHost(host, localHostName: localHostName),
                  decodedPath.hasPrefix("/") else {
                return nil
            }
            if let fragment = components.fragment, !fragment.isEmpty {
                let literalWithFragment = decodedPath + "#" + fragment
                if !fileExists(decodedPath), fileExists(literalWithFragment) {
                    return URL(fileURLWithPath: literalWithFragment)
                }
            }
            let resolvedPath = stripLineSuffixIfNeeded(decodedPath, fileExists: fileExists)
            return URL(fileURLWithPath: resolvedPath)
        }

        let afterScheme = raw.dropFirst("file:".count)
        let host: String
        let rawPathWithExtras: String
        if afterScheme.hasPrefix("//") {
            let remainder = afterScheme.dropFirst(2)
            guard let slashIndex = remainder.firstIndex(of: "/") else { return nil }
            host = String(remainder[..<slashIndex])
            rawPathWithExtras = String(remainder[slashIndex...])
        } else if afterScheme.hasPrefix("/") {
            host = ""
            rawPathWithExtras = String(afterScheme)
        } else {
            return nil
        }

        guard isAllowedLocalFileHost(host, localHostName: localHostName) else { return nil }
        let decodedFull = rawPathWithExtras.removingPercentEncoding ?? rawPathWithExtras
        if fileExists(decodedFull) {
            return URL(fileURLWithPath: decodedFull)
        }
        let strippedExtras = rawPathWithExtras.split(
            maxSplits: 1,
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == "#" || $0 == "?" }
        ).first.map(String.init) ?? rawPathWithExtras
        let decodedPath = strippedExtras.removingPercentEncoding ?? strippedExtras
        guard decodedPath.hasPrefix("/") else { return nil }
        let resolvedPath = stripLineSuffixIfNeeded(decodedPath, fileExists: fileExists)
        return URL(fileURLWithPath: resolvedPath)
    }

    private static func isAllowedLocalFileHost(_ host: String, localHostName: String) -> Bool {
        if host.isEmpty { return true }
        let loweredHost = host.lowercased()
        if loweredHost == "localhost" { return true }
        let loweredLocal = localHostName.lowercased()
        if !loweredLocal.isEmpty, loweredHost == loweredLocal { return true }
        let shortHost = loweredHost.hasSuffix(".local")
            ? String(loweredHost.dropLast(".local".count))
            : loweredHost
        let shortLocal = loweredLocal.hasSuffix(".local")
            ? String(loweredLocal.dropLast(".local".count))
            : loweredLocal
        return !shortLocal.isEmpty && shortHost == shortLocal
    }

    private static func resolveExternalURI(_ raw: String) -> URL? {
        let url = URL(string: raw) ?? URL(string: raw, encodingInvalidCharacters: true)
        guard let url,
              let scheme = url.scheme?.lowercased(),
              !blockedSchemes.contains(scheme) else {
            return nil
        }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
        }
        return url
    }

    private static func resolveLocalPath(
        _ raw: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool
    ) -> URL? {
        if raw.hasPrefix("/") || raw.hasPrefix("~/") {
            let expandedRaw = NSString(string: raw).expandingTildeInPath
            if fileExists(expandedRaw) {
                return URL(fileURLWithPath: expandedRaw)
            }
            let stripped = stripFragmentAndQuery(expandedRaw)
            let resolved = stripLineSuffixIfNeeded(stripped, fileExists: fileExists)
            return URL(fileURLWithPath: resolved)
        }

        guard let workingDirectory else { return nil }
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDir.isEmpty else { return nil }
        let baseDir = NSString(string: trimmedDir).expandingTildeInPath
        let baseURL = URL(fileURLWithPath: baseDir, isDirectory: true)

        let directCandidate = URL(fileURLWithPath: raw, relativeTo: baseURL).standardizedFileURL.path
        if fileExists(directCandidate) {
            return URL(fileURLWithPath: directCandidate)
        }

        let strippedCandidate = URL(
            fileURLWithPath: stripFragmentAndQuery(raw),
            relativeTo: baseURL
        ).standardizedFileURL.path
        let resolved = stripLineSuffixIfNeeded(strippedCandidate, fileExists: fileExists)
        guard fileExists(resolved) else { return nil }
        return URL(fileURLWithPath: resolved)
    }

    private static func stripFragmentAndQuery(_ path: String) -> String {
        path.split(
            maxSplits: 1,
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == "#" || $0 == "?" }
        ).first.map(String.init) ?? path
    }

    private static func stripLineSuffixIfNeeded(_ path: String, fileExists: (String) -> Bool) -> String {
        guard !fileExists(path) else { return path }
        guard let stripped = strippingLineColumnSuffix(path), fileExists(stripped) else {
            return path
        }
        return stripped
    }

    private static func strippingLineColumnSuffix(_ path: String) -> String? {
        guard let lastColon = path.lastIndex(of: ":") else { return nil }
        let trailing = path[path.index(after: lastColon)...]
        guard !trailing.isEmpty, trailing.allSatisfy(\.isASCII), trailing.allSatisfy(\.isNumber) else {
            return nil
        }
        let prefix = String(path[..<lastColon])
        guard !prefix.isEmpty else { return nil }
        if let prevColon = prefix.lastIndex(of: ":") {
            let middle = prefix[prefix.index(after: prevColon)...]
            if !middle.isEmpty, middle.allSatisfy(\.isASCII), middle.allSatisfy(\.isNumber) {
                let withoutBoth = String(prefix[..<prevColon])
                if !withoutBoth.isEmpty {
                    return withoutBoth
                }
            }
        }
        return prefix
    }
}

enum GhosttyMouseCursor {
    @MainActor
    static func cursor(for shape: ghostty_action_mouse_shape_e, isHoveringLink: Bool) -> NSCursor {
        if isHoveringLink {
            return .pointingHand
        }
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_POINTER:
            return .pointingHand
        case GHOSTTY_MOUSE_SHAPE_TEXT:
            return .iBeam
        case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT:
            return .iBeamCursorForVerticalLayout
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR:
            return .crosshair
        case GHOSTTY_MOUSE_SHAPE_GRAB:
            return .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING:
            return .closedHand
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP:
            return .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_COPY:
            return .dragCopy
        case GHOSTTY_MOUSE_SHAPE_ALIAS:
            return .dragLink
        case GHOSTTY_MOUSE_SHAPE_CONTEXT_MENU:
            return .contextualMenu
        case GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_COL_RESIZE:
            return .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_ROW_RESIZE:
            return .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_N_RESIZE:
            return .resizeUp
        case GHOSTTY_MOUSE_SHAPE_S_RESIZE:
            return .resizeDown
        case GHOSTTY_MOUSE_SHAPE_E_RESIZE:
            return .resizeRight
        case GHOSTTY_MOUSE_SHAPE_W_RESIZE:
            return .resizeLeft
        default:
            return .arrow
        }
    }
}

struct GhosttyTerminalLinkState {
    struct ActiveLeftMouseDown {
        let x: Double
        let y: Double
        let clickCount: Int
        let modifierFlags: NSEvent.ModifierFlags
        let linkURL: String?
        var didDrag = false
    }

    var currentMouseShape: ghostty_action_mouse_shape_e = GHOSTTY_MOUSE_SHAPE_TEXT
    var hoveredLinkURL: String?
    var didOpenURLDuringCurrentClick = false
    var activeLeftMouseDown: ActiveLeftMouseDown?
    var openURLHandler: (@MainActor (String, ghostty_action_open_url_kind_e, String?) -> Bool)?
    var openResolvedURLHandler: (@MainActor (URL, ghostty_action_open_url_kind_e) -> Bool)?
}

extension GhosttyMetalView {
    var resolvedCursor: NSCursor {
        GhosttyMouseCursor.cursor(
            for: linkState.currentMouseShape,
            isHoveringLink: linkState.hoveredLinkURL != nil
        )
    }

    func handleMouseShapeDidChange(_ shape: ghostty_action_mouse_shape_e) {
        guard linkState.currentMouseShape != shape else { return }
        linkState.currentMouseShape = shape
        syncCursorIfPointerInside()
    }

    func handleMouseOverLinkDidChange(_ url: String?) {
        let normalized = url?.isEmpty == false ? url : nil
        guard linkState.hoveredLinkURL != normalized else { return }
        linkState.hoveredLinkURL = normalized
        syncCursorIfPointerInside()
    }

    func handleOpenURL(_ rawURL: String, kind: ghostty_action_open_url_kind_e) {
        linkState.didOpenURLDuringCurrentClick = true
        if let openURLHandler = linkState.openURLHandler {
            _ = openURLHandler(rawURL, kind, currentWorkingDirectory)
            return
        }
        guard let url = GhosttyTerminalLinkOpener.resolveURL(
            from: rawURL,
            workingDirectory: rendersRemote ? nil : currentWorkingDirectory,
            restrictToWebSchemes: rendersRemote
        ) else {
            return
        }
        if let openResolvedURLHandler = linkState.openResolvedURLHandler {
            _ = openResolvedURLHandler(url, kind)
            return
        }
        _ = GhosttyTerminalLinkOpener.openResolvedURL(url, kind: kind)
    }

    func syncCursorIfPointerInside() {
        guard let window, window.isVisible else { return }
        let pointInView = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(pointInView) else { return }
        resolvedCursor.set()
        window.invalidateCursorRects(for: self)
    }

    func updateHoverLink(
        surface: ghostty_surface_t,
        x: Double,
        y: Double,
        modifierFlags: NSEvent.ModifierFlags,
        forceRefresh: Bool = false
    ) {
        let eventMods = ghosttyModsForLink(modifierFlags)
        guard GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(
            modifierFlags: modifierFlags,
            pressedMouseButtons: NSEvent.pressedMouseButtons
        ) else {
            if forceRefresh, linkState.hoveredLinkURL != nil {
                ghostty_surface_mouse_pos(surface, -1, -1, eventMods)
            }
            ghostty_surface_mouse_pos(surface, x, y, eventMods)
            return
        }

        let isCaptured = ghostty_surface_mouse_captured(surface)
        let probeMods = GhosttyTerminalLinkPolicy.linkProbeModifiers(isMouseCaptured: isCaptured)
        if forceRefresh {
            ghostty_surface_mouse_pos(surface, -1, -1, probeMods)
        }
        ghostty_surface_mouse_pos(surface, x, y, probeMods)
        if linkState.hoveredLinkURL == nil, probeMods.rawValue != eventMods.rawValue {
            ghostty_surface_mouse_pos(surface, x, y, eventMods)
        }
    }

    func refreshHoverLinkAtCurrentPointer(modifierFlags: NSEvent.ModifierFlags) {
        guard let surface, let window, window.isVisible else { return }
        guard NSEvent.pressedMouseButtons == 0 else { return }
        let pointInView = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(pointInView) else { return }
        updateHoverLink(
            surface: surface,
            x: Double(pointInView.x),
            y: Double(bounds.height - pointInView.y),
            modifierFlags: modifierFlags,
            forceRefresh: true
        )
    }

    /// Queries the live terminal grid while Ghostty's left button is still up.
    /// Never call this after `GHOSTTY_MOUSE_PRESS` has been sent to Ghostty,
    /// because moving the pointer to `(-1, -1)` while pressed would drag a
    /// selection toward the top-left corner.
    func probeLiveLinkBeforePress(
        surface: ghostty_surface_t,
        x: Double,
        y: Double,
        isMouseCaptured: Bool
    ) -> String? {
        let probeMods = GhosttyTerminalLinkPolicy.linkProbeModifiers(isMouseCaptured: isMouseCaptured)
        ghostty_surface_mouse_pos(surface, -1, -1, probeMods)
        ghostty_surface_mouse_pos(surface, x, y, probeMods)
        return linkState.hoveredLinkURL
    }

    /// Attempts to open a link on a deferred (mouse-captured) single click.
    /// Probes the live grid before sending any press/release to Ghostty; if no
    /// link is present under the click, returns `false` without emitting mouse
    /// button events so the caller can forward the normal click to tmux/TUI.
    func attemptOpenDeferredLinkClick(
        surface: ghostty_surface_t,
        x: Double,
        y: Double,
        isMouseCaptured: Bool
    ) -> Bool {
        guard let targetURL = probeLiveLinkBeforePress(
            surface: surface,
            x: x,
            y: y,
            isMouseCaptured: isMouseCaptured
        ) else {
            return false
        }

        let probeMods = GhosttyTerminalLinkPolicy.linkProbeModifiers(isMouseCaptured: isMouseCaptured)
        linkState.didOpenURLDuringCurrentClick = false
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, probeMods)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, probeMods)
        if !linkState.didOpenURLDuringCurrentClick {
            handleOpenURL(targetURL, kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        }
        return true
    }

    /// Completes a non-deferred single click that started on a link (e.g. plain
    /// shell without tmux mouse capture, or an explicit ⇧⌘+click).
    func completeActiveLinkClick(
        surface: ghostty_surface_t,
        active: GhosttyTerminalLinkState.ActiveLeftMouseDown,
        isMouseCaptured: Bool
    ) -> Bool {
        guard let targetURL = active.linkURL else { return false }
        let probeMods = GhosttyTerminalLinkPolicy.linkProbeModifiers(isMouseCaptured: isMouseCaptured)
        linkState.didOpenURLDuringCurrentClick = false
        ghostty_surface_mouse_pos(surface, active.x, active.y, probeMods)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, probeMods)
        if !linkState.didOpenURLDuringCurrentClick {
            handleOpenURL(targetURL, kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        }
        return true
    }
}
