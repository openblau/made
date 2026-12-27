import AppKit
import GhosttyKit

/// Upload seam invoked when local Finder files are dropped onto a remote Drone
/// Ghostty surface (`DRONE-REX-19`). Returning `true` accepts the drop; when
/// `nil`, remote surfaces reject local file drops instead of pasting Mac paths.
typealias RemoteFileDropUploadHandler = @MainActor (_ fileURLs: [URL], _ pane: Pane) -> Bool

/// Compact per-view rendering, multi-display, occlusion, and remote input state
/// stored on `GhosttyMetalView` without inflating `GhosttyTerminal.swift`.
struct GhosttySurfaceRenderState {
    var lastAppliedDisplayID: CGDirectDisplayID?
    var pendingStyleRefresh = false
    var isPreConnectHidden = false
    var lastReportedSurfaceFocus: Bool?
    var lastRemoteMouseCell: (col: Int, row: Int, buttons: Int, mods: UInt32)?
    var onRemoteFileDropUpload: RemoteFileDropUploadHandler?
    var onDisplayIDApplied: ((CGDirectDisplayID) -> Void)?
}

/// Coordinates Metal surface occlusion and deferred style updates across active,
/// warm-neighbor, occluded, and pre-connect Drone terminal states.
enum SurfaceRenderPolicy {
    static func shouldRenderMetal(
        isPresentationActive: Bool,
        isPreConnectHidden: Bool,
        isWindowOccludedVisible: Bool
    ) -> Bool {
        isPresentationActive && !isPreConnectHidden && isWindowOccludedVisible
    }

    static func shouldDeferStyleUpdate(
        isInitial: Bool,
        isPresentationActive: Bool,
        isHidden: Bool,
        isPreConnectHidden: Bool,
        isWindowOccludedVisible: Bool
    ) -> Bool {
        guard !isInitial else { return false }
        return !shouldRenderMetal(
            isPresentationActive: isPresentationActive && !isHidden,
            isPreConnectHidden: isPreConnectHidden,
            isWindowOccludedVisible: isWindowOccludedVisible
        )
    }
}

/// Cache key for finalized `ghostty_config_t` objects in `GhosttyRuntime`.
/// Quantizes font size to 0.1 pt steps so zoom/theme toggles reuse finalized
/// configs with zero per-pane temp `.conf` disk writes.
struct GhosttySurfaceConfigCacheKey: Hashable, Sendable {
    let fontSizeTenths: Int
    let dark: Bool

    init(fontSize: CGFloat, dark: Bool) {
        self.fontSizeTenths = max(10, Int((fontSize * 10.0).rounded()))
        self.dark = dark
    }

    var formattedFontSize: String {
        String(format: "%.1f", Double(fontSizeTenths) / 10.0)
    }
}

extension GhosttyMetalView {
    static let maxVisibleViewportBytes = 128 * 1_024

    /// Controls whether a pre-connect / access-gated Drone surface should draw
    /// Metal frames. Keeps layout active so exact grid metrics remain available
    /// while driving `ghostty_surface_set_occlusion(surface, false)` for 0 GPU draws.
    func setSurfaceRenderVisible(_ visible: Bool) {
        let nextHidden = !visible
        guard renderState.isPreConnectHidden != nextHidden else { return }
        renderState.isPreConnectHidden = nextHidden
        syncSurfaceOcclusion()
        if visible, renderState.pendingStyleRefresh, let surface {
            applySurfaceStyleIfNeeded(surface: surface)
        }
    }

    /// Synchronizes Ghostty's CVDisplayLink / ProMotion display ID across 120 Hz
    /// built-in and 60 Hz external displays.
    func syncDisplayIDIfNeeded(surface: ghostty_surface_t, screen: NSScreen? = nil) {
        guard let targetScreen = screen ?? window?.screen ?? Self.likelyTargetScreenForDisplaySync(),
              let screenNumber = targetScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return
        }
        let displayID = CGDirectDisplayID(screenNumber.uint32Value)
        guard displayID != 0, renderState.lastAppliedDisplayID != displayID else { return }
        renderState.lastAppliedDisplayID = displayID
        ghostty_surface_set_display_id(surface, displayID)
        renderState.onDisplayIDApplied?(displayID)
    }

    /// Returns the surface's exact `(columns, rows, xpixel, ypixel)` dimensions
    /// clamped to `DroneLimits`, ensuring new remote terminals start directly at
    /// live geometry with zero `80x24` startup reflow flash.
    func currentRemoteTerminalSize() -> DroneResizeBody? {
        guard let surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return nil }
        let columns = min(size.columns, DroneLimits.maxTerminalColumns)
        let rows = min(size.rows, DroneLimits.maxTerminalRows)
        let xpixel = size.width_px > 0
            ? UInt16(min(UInt32(DroneLimits.maxTerminalPixelDimension), size.width_px))
            : nil
        let ypixel = size.height_px > 0
            ? UInt16(min(UInt32(DroneLimits.maxTerminalPixelDimension), size.height_px))
            : nil
        return DroneResizeBody(columns: columns, rows: rows, xpixel: xpixel, ypixel: ypixel)
    }

    /// Reads visible viewport text directly from Ghostty (`GHOSTTY_POINT_VIEWPORT`),
    /// always paired with `ghostty_surface_free_text` on `@MainActor` and strictly
    /// bounded to `maxBytes` (`#324` `visibleContents()` & `DRONE-REX-21` hover previews).
    func readVisibleViewportText(maxBytes: Int = GhosttyMetalView.maxVisibleViewportBytes) -> String? {
        guard let surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return nil }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT,
                coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                x: 0,
                y: 0
            ),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: UInt32(size.columns - 1),
                y: UInt32(size.rows - 1)
            ),
            rectangle: false
        )
        var result = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &result) else { return nil }
        defer { ghostty_surface_free_text(surface, &result) }
        guard let ptr = result.text else { return "" }
        let limit = max(0, maxBytes)
        let rawLength = result.text_len > 0 ? Int(result.text_len) : strnlen(ptr, limit)
        let boundedLength = min(rawLength, limit)
        return ptr.withMemoryRebound(to: UInt8.self, capacity: boundedLength) { bytes in
            String(decoding: UnsafeBufferPointer(start: bytes, count: boundedLength), as: UTF8.self)
        }
    }

    /// Deduplicates intra-cell pointer motion on `rendersRemote` surfaces while a
    /// remote TUI has captured the mouse, cutting redundant SGR motion traffic.
    func shouldSuppressRemoteMouseMotion(
        surface: ghostty_surface_t,
        x: Double,
        y: Double,
        modifierFlags: NSEvent.ModifierFlags,
        pressedMouseButtons: Int
    ) -> Bool {
        guard rendersRemote, ghostty_surface_mouse_captured(surface) else {
            renderState.lastRemoteMouseCell = nil
            return false
        }
        let size = ghostty_surface_size(surface)
        guard size.cell_width_px > 0, size.cell_height_px > 0 else { return false }
        let scale = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let col = max(0, Int((x * scale) / Double(size.cell_width_px)))
        let row = max(0, Int((y * scale) / Double(size.cell_height_px)))
        let mods = ghosttyModsForLink(modifierFlags).rawValue
        let next = (col: col, row: row, buttons: pressedMouseButtons, mods: mods)
        if let previous = renderState.lastRemoteMouseCell,
           previous.col == next.col,
           previous.row == next.row,
           previous.buttons == next.buttons,
           previous.mods == next.mods {
            return true
        }
        renderState.lastRemoteMouseCell = next
        return false
    }

    private static func likelyTargetScreenForDisplaySync() -> NSScreen? {
        if let screen = NSApp.keyWindow?.screen { return screen }
        if let screen = NSApp.mainWindow?.screen { return screen }
        for window in NSApp.windows where window.isVisible {
            if let screen = window.screen { return screen }
        }
        return NSScreen.main
    }
}

// MARK: - Ghostty Event & Modifier Helpers

func eventModifierFlags(mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
    var flags = NSEvent.ModifierFlags()
    if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { flags.insert(.shift) }
    if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { flags.insert(.control) }
    if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { flags.insert(.option) }
    if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { flags.insert(.command) }
    return flags
}

func ghosttyMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
    var mods: UInt32 = GHOSTTY_MODS_NONE.rawValue
    let rawFlags = flags.rawValue

    if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
    if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
    if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
    if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
    if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }

    if flags.contains(.shift), rawFlags & UInt(NX_DEVICERSHIFTKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue
    }
    if flags.contains(.control), rawFlags & UInt(NX_DEVICERCTLKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_CTRL_RIGHT.rawValue
    }
    if flags.contains(.option), rawFlags & UInt(NX_DEVICERALTKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_ALT_RIGHT.rawValue
    }
    if flags.contains(.command), rawFlags & UInt(NX_DEVICERCMDKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_SUPER_RIGHT.rawValue
    }

    return ghostty_input_mods_e(rawValue: mods)
}

extension NSEvent {
    func ghosttyKeyEvent(
        _ action: ghostty_input_action_e,
        translationMods: NSEvent.ModifierFlags? = nil
    ) -> ghostty_input_key_s {
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(keyCode)
        key.text = nil
        key.composing = false

        key.mods = ghosttyMods(modifierFlags)
        key.consumed_mods = ghosttyMods((translationMods ?? modifierFlags).subtracting([.control, .command]))

        if type == .keyDown || type == .keyUp,
           let chars = characters(byApplyingModifiers: []),
           let codepoint = chars.unicodeScalars.first {
            key.unshifted_codepoint = codepoint.value
        } else {
            key.unshifted_codepoint = 0
        }

        return key
    }

    var ghosttyCharacters: String? {
        guard let characters else { return nil }

        if characters.count == 1,
           let scalar = characters.unicodeScalars.first {
            if scalar.value < 0x20 {
                return self.characters(byApplyingModifiers: modifierFlags.subtracting(.control))
            }

            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF {
                return nil
            }
        }

        return characters
    }
}
