import AppKit
import ScreenCaptureKit
import Testing
@testable import Pilot

/// cacheDisplay omits compositor-backed controls and Metal content. Capture
/// only this test process's fixture window, including occluded regions.
@MainActor
enum SnapshotCapture {
    static func png(_ fixture: NSWindow, scale: Int = 2, includingChildren: Bool = false) async throws -> Data {
        // Ordering an attached sheet independently can interrupt presentation
        // or produce a fully transparent image. Capture its parent instead.
        let window = fixture.sheetParent ?? fixture
        let orderedHere = !window.isVisible
        if orderedHere { orderForCapture(window) }
        defer { if orderedHere { window.orderOut(nil) } }
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        // The window server can still be ordering or resizing the backing
        // surface. Re-query the window on each retry, up to about 3 seconds.
        var delay = 100
        while true {
            try await Task.sleep(for: .milliseconds(delay))
            do {
                return try await capture(window, scale: scale, includingChildren: includingChildren)
            } catch {
                try Task.checkCancellation()
                if delay >= 1_600 {
                    throw SnapshotError.renderFailed("Could not capture \(window.frame) after retries (\(error))")
                }
                delay *= 2
            }
        }
    }

    private static func orderForCapture(_ window: NSWindow) {
        window.animationBehavior = .none
        window.orderBack(nil)
    }

    private static func capture(_ window: NSWindow, scale: Int, includingChildren: Bool) async throws -> Data {
        let content = try await SCShareableContent.currentProcess
        guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw SnapshotError.renderFailed("Missing fixture window")
        }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width.rounded()) * scale
        config.height = Int(window.frame.height.rounded()) * scale
        guard config.width > 0, config.height > 0 else {
            throw SnapshotError.renderFailed("Empty fixture frame \(window.frame)")
        }
        // Without this, a window on a display that is not Retina fills only a
        // quarter of the image.
        config.scalesToFit = true
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = includingChildren || window.attachedSheet != nil
        let filter = SCContentFilter(desktopIndependentWindow: target)
        defer { withExtendedLifetime((content, filter, config)) {} }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let bitmap = NSBitmapImageRep(cgImage: image)
        try validate(bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotError.renderFailed("Could not encode fixture window")
        }
        return png
    }

    /// Mount a pane without the rest of the workspace for interaction tests.
    static func mountPane(_ controller: NSViewController, in window: NSWindow) {
        window.contentViewController = controller
        let material = PilotMaterialView(content: PilotPanelView(), cornerRadius: 0)
        controller.view.addSubview(material, positioned: .below, relativeTo: nil)
        material.cockpitPinToEdges(of: controller.view)
    }

    /// Give standalone controls the same material as a mounted pane.
    static func png(_ view: NSView) async throws -> Data {
        if let window = view.window {
            let prior = window.appearance
            defer { window.appearance = prior }
            window.appearance = view.effectiveAppearance
            return try await png(window)
        }
        let window = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.appearance = view.effectiveAppearance
        let surface = PilotMaterialView(content: PilotPanelView(), cornerRadius: 0)
        window.contentView = surface
        surface.addSubview(view)
        defer { view.removeFromSuperview(); window.close() }
        return try await png(window)
    }

    static func writeBoth(_ window: NSWindow, to directory: URL?, name: String, attach: Bool = false) async throws {
        let prior = window.appearance
        defer { window.appearance = prior }
        let orderedHere = !window.isVisible
        if orderedHere { orderForCapture(window) }
        defer { if orderedHere { window.orderOut(nil) } }
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            window.appearance = NSAppearance(named: appearance)
            let data = try await png(window)
            let file = "\(name)-\(suffix).png"
            if let directory { try data.write(to: directory.appendingPathComponent(file), options: .atomic) }
            if attach { Attachment.record(data, named: file) }
        }
    }

    /// A large, fully transparent PNG can still pass a file-size check.
    static func validate(_ bitmap: NSBitmapImageRep) throws {
        var visible = 0
        var lowest: CGFloat = 1
        var highest: CGFloat = 0
        let count = 48
        for y in 0..<count {
            for x in 0..<count {
                guard let pixel = bitmap.colorAt(x: (2 * x + 1) * bitmap.pixelsWide / (2 * count),
                                                 y: (2 * y + 1) * bitmap.pixelsHigh / (2 * count))?.usingColorSpace(.sRGB),
                      pixel.alphaComponent > 0.9 else { continue }
                visible += 1
                lowest = min(lowest, pixel.brightnessComponent)
                highest = max(highest, pixel.brightnessComponent)
            }
        }
        guard visible > count * count * 9 / 10, highest - lowest > 0.08 else {
            throw SnapshotError.renderFailed("Transparent or blank fixture window (\(visible) visible samples, brightness \(lowest)...\(highest))")
        }
    }
}
