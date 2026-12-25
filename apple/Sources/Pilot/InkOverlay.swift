import AppKit
import Observation
import PaperKit
import PencilKit

struct RemoteInkStroke {
    var color: NSColor
    var width: CGFloat
    var points: [CGPoint]
}

@MainActor
@Observable
final class RemoteInkModel {
    private(set) var strokes: [RemoteInkStroke] = []
    private(set) var changeID = 0
    /// Running point total across `strokes`, kept so the protocol ceilings can
    /// be checked against the whole drawing before a peer message mutates it.
    private(set) var pointCount = 0
    /// True after a peer message was rejected, until a `.replaceDrawing` or
    /// `.clear` is accepted. Incremental `.addStroke` / `.undo` messages assume
    /// every earlier message was applied, so while this is set they are
    /// refused instead of landing at the wrong index (issue #431).
    private(set) var isAwaitingResync = false

    /// Called when Pilot edits the remote ink (undo/clear) so the change can be
    /// forwarded to the iPad, which owns the authoritative PencilKit drawing and
    /// echoes the corrected drawing back via `.replaceDrawing`.
    var onLocalEdit: ((AnnotationMessage) -> Void)?

    var hasInk: Bool {
        !strokes.isEmpty
    }

    /// Applies a peer annotation message. Returns `false`, leaving the ink
    /// untouched, when the result would exceed the protocol's total stroke or
    /// point ceilings; `FrameProtocol` bounds each message, and this bounds the
    /// running total that incremental `addStroke` messages accumulate. The
    /// caller must not acknowledge a rejected message. After a rejection the
    /// model also refuses every incremental message until a full
    /// `.replaceDrawing` (itself bounded) or `.clear` restores agreement, so a
    /// later `.undo` / `.addStroke` never assumes the rejected one was applied.
    @discardableResult
    func handle(_ message: AnnotationMessage) -> Bool {
        switch message {
        case .replaceDrawing(let drawing):
            guard Self.withinLimits(
                strokeCount: drawing.strokes.count,
                pointCount: drawing.strokes.reduce(0) { $0 + $1.points.count }
            ) else { return reject() }
            strokes = drawing.strokes.map(Self.makeStroke)
            pointCount = strokes.reduce(0) { $0 + $1.points.count }
            isAwaitingResync = false
        case .addStroke(let stroke):
            guard !isAwaitingResync else { return false }
            guard Self.withinLimits(
                strokeCount: strokes.count + 1,
                pointCount: pointCount + stroke.points.count
            ) else { return reject() }
            // Each incoming line is its own undo-stack entry.
            strokes.append(Self.makeStroke(from: stroke))
            pointCount += stroke.points.count
        case .clear:
            strokes.removeAll()
            pointCount = 0
            isAwaitingResync = false
        case .undo:
            guard !isAwaitingResync else { return false }
            if !strokes.isEmpty { pointCount -= strokes.removeLast().points.count }
        }
        changeID += 1
        return true
    }

    /// Refuses a message and stops applying incremental ones until the next
    /// full replacement or clear.
    private func reject() -> Bool {
        isAwaitingResync = true
        return false
    }

    private static func withinLimits(strokeCount: Int, pointCount: Int) -> Bool {
        strokeCount <= FrameProtocol.maxAnnotationStrokes
            && pointCount <= FrameProtocol.maxAnnotationPoints
    }

    /// Undo the last remote stroke. Optimistically drops it locally for instant
    /// feedback and asks the iPad to undo too; the iPad's echoed drawing
    /// reconciles any mismatch.
    func undo() {
        guard !strokes.isEmpty else { return }
        pointCount -= strokes.removeLast().points.count
        changeID += 1
        onLocalEdit?(.undo)
    }

    /// Clear all remote ink on both Pilot and the iPad.
    func clear() {
        guard !strokes.isEmpty else { return }
        strokes.removeAll()
        pointCount = 0
        changeID += 1
        onLocalEdit?(.clear)
    }

    private static func makeStroke(from stroke: AnnotationStroke) -> RemoteInkStroke {
        RemoteInkStroke(
            color: NSColor(
                calibratedRed: CGFloat(stroke.color.red),
                green: CGFloat(stroke.color.green),
                blue: CGFloat(stroke.color.blue),
                alpha: CGFloat(stroke.color.alpha)
            ),
            width: CGFloat(stroke.width),
            points: stroke.points.map { CGPoint(x: $0.x, y: $0.y) }
        )
    }
}

/// PaperKit owns the drawing tools, selection, and markup editing. Each overlay
/// has its own canvas and undo manager, so Main and Extendo remain independent.
@MainActor
final class InkOverlayViewController: NSViewController, @MainActor PaperMarkupViewController.Delegate, NSMenuItemValidation {
    let markupController = PaperMarkupViewController(supportedFeatureSet: .latest)
    let toolPicker = MarkupToolbarViewController(supportedFeatureSet: .latest)
    private let annotationUndoManager = AnnotationUndoManager()
    private let onDismiss: () -> Void
    private var undoButton: NSButton?
    private var clearButton: NSButton?
    private var keyMonitor: Any?
    private var undoObservers: [NSObjectProtocol] = []
    private var canvasBounds = CGRect.zero
    private var lastMarkup: PaperMarkup?
    private var isApplyingMarkup = false
    private var dismissed = false

    override var undoManager: UndoManager? { annotationUndoManager }

    init(onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = InkAnnotationView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        root.annotationUndoManager = annotationUndoManager
        root.onLayout = { [weak self] bounds in self?.updateCanvasBounds(bounds) }
        root.onWindowChange = { [weak self] window in self?.updateKeyMonitor(for: window) }
        root.onUndo = { [weak self] in self?.performUndo() }
        root.onRedo = { [weak self] in self?.performRedo() }
        view = root
        markupController.delegate = self
        markupController.isEditable = true
        markupController.zoomRange = 1...1
        markupController.indirectPointerTouchMode = .drawing
        markupController.drawingTool = PKInkingTool(.pen, color: .systemRed, width: 3)
        markupController.contentView = NSView()
        if #available(macOS 27.0, *) {
            markupController.scrollConfiguration.isScrollEnabled = false
            markupController.scrollConfiguration.visibleScrollIndicators = []
        }
        addChild(markupController)
        shellPin(markupController.view, to: view)
        markupController.view.layer?.backgroundColor = NSColor.clear.cgColor

        toolPicker.delegate = markupController
        toolPicker.indirectPointerTouchModes = [.drawing, .selection]
        toolPicker.selectedIndirectPointerTouchMode = .drawing
        toolPicker.selectedDrawingTool = markupController.drawingTool
        addChild(toolPicker)
        toolPicker.view.setAccessibilityLabel("Annotation tools")
        toolPicker.view.setAccessibilityIdentifier("annotation.native-tool-picker")

        let undo = CaptureActionButton(CapturePaneAction(title: "Undo annotation", symbol: "arrow.uturn.backward", perform: { [weak self] in
            self?.performUndo()
        }), iconOnly: true)
        undoButton = undo
        let clear = CaptureActionButton(CapturePaneAction(title: "Clear annotations", symbol: "trash", perform: { [weak self] in
            self?.clearAnnotations()
        }), iconOnly: true)
        clearButton = clear
        let done = CaptureActionButton(CapturePaneAction(title: "Done", symbol: "checkmark", perform: { [weak self] in self?.dismissInk() }))
        let actions = PilotUI.hStack([undo, clear, done], spacing: 5)
        let actionGlass = PilotGlassView(content: actions, cornerRadius: 18)
        let controls = PilotUI.vStack([toolPicker.view, actionGlass], spacing: 8)
        controls.alignment = .centerX
        controls.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            controls.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 4),
            controls.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -4),
        ])
        for name in [Notification.Name.NSUndoManagerDidCloseUndoGroup, .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: annotationUndoManager, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateControls() }
            })
        }
        updateCanvasBounds(root.bounds)
        updateControls()
    }

    private func updateCanvasBounds(_ bounds: CGRect) {
        markupController.view.layer?.backgroundColor = NSColor.clear.cgColor
        guard bounds.width > 0, bounds.height > 0, bounds != canvasBounds else { return }
        canvasBounds = bounds
        var markup = markupController.markup ?? PaperMarkup(bounds: bounds)
        markup.bounds = bounds
        if #available(macOS 27.0, *) { markup.backgroundColor = NSColor.clear.cgColor }
        applyMarkup(markup)
        markupController.contentView?.frame = bounds
        markupController.setContentVisibleFrame(bounds, animated: false)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(markupController)
    }

    // Pilot mounts the canvas directly above the window chrome. Track the
    // actual attachment even when controller appearance callbacks do not run.
    private func updateKeyMonitor(for window: NSWindow?) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        guard let window else { return }
        if !dismissed { window.makeFirstResponder(markupController) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window,
                  InkEscapePolicy.overlayOwnsKeyEvent(in: event.window ?? NSApp.keyWindow, overlayWindow: window) else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53, modifiers.isEmpty {
                self.dismissInk()
                return nil
            }
            // Tool-picker popovers/panels are separate windows, so Cmd+Z /
            // Shift+Cmd+Z while a popover is key would otherwise miss the
            // overlay's responder chain.
            if event.window !== window,
               event.charactersIgnoringModifiers?.lowercased() == "z" {
                if modifiers == .command {
                    self.performUndo()
                    return nil
                }
                if modifiers == [.command, .shift] {
                    self.performRedo()
                    return nil
                }
            }
            return event
        }
    }

    override func viewWillDisappear() {
        annotationUndoManager.removeAllActions()
        super.viewWillDisappear()
    }

    override func cancelOperation(_ sender: Any?) { dismissInk() }

    @objc func undo(_ sender: Any?) { performUndo() }
    @objc func redo(_ sender: Any?) { performRedo() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): annotationUndoManager.canUndo
        case #selector(redo(_:)): annotationUndoManager.canRedo
        default: true
        }
    }

    func performUndo() {
        guard annotationUndoManager.canUndo else { return }
        annotationUndoManager.undo()
        updateControls()
    }

    func performRedo() {
        guard annotationUndoManager.canRedo else { return }
        annotationUndoManager.redo()
        updateControls()
    }

    func clearAnnotations() {
        var empty = PaperMarkup(bounds: canvasBounds)
        if #available(macOS 27.0, *) { empty.backgroundColor = NSColor.clear.cgColor }
        applyMarkup(empty)
        annotationUndoManager.removeAllActions()
        updateControls()
    }

    private func dismissInk() {
        guard !dismissed else { return }
        dismissed = true
        clearAnnotations()
        onDismiss()
    }

    func paperMarkupViewControllerDidChangeMarkup(_ paperMarkupViewController: PaperMarkupViewController) {
        // PaperKit reports edits asynchronously. A report still in flight when
        // the overlay is dismissed must not register undo on the cleared canvas.
        guard !dismissed, let markup = paperMarkupViewController.markup else { return }
        // Setting `markupController.markup` during undo, redo, resize, or clear
        // fires this delegate synchronously with a re-stamped PaperMarkup that
        // is not `==` to the assigned snapshot. Sync `lastMarkup` without
        // registering a spurious undo/redo entry.
        if isApplyingMarkup || annotationUndoManager.isUndoing || annotationUndoManager.isRedoing {
            lastMarkup = markup
            return
        }
        guard markup != lastMarkup else { return }
        if let previous = lastMarkup {
            // PaperKit delivers edits over XPC rather than AppKit's local event
            // loop, so wrap each discrete edit in its own closed undo group.
            annotationUndoManager.beginUndoGrouping()
            annotationUndoManager.registerUndo(withTarget: self) { $0.restoreMarkup(previous) }
            annotationUndoManager.setActionName("Annotation")
            annotationUndoManager.endUndoGrouping()
        }
        lastMarkup = markup
        updateControls()
    }

    private func restoreMarkup(_ markup: PaperMarkup) {
        if let current = lastMarkup ?? markupController.markup {
            annotationUndoManager.registerUndo(withTarget: self) { $0.restoreMarkup(current) }
            annotationUndoManager.setActionName("Annotation")
        }
        var restored = markup
        if restored.bounds != canvasBounds { restored.bounds = canvasBounds }
        if #available(macOS 27.0, *), restored.backgroundColor != NSColor.clear.cgColor {
            restored.backgroundColor = NSColor.clear.cgColor
        }
        applyMarkup(restored)
    }

    private func applyMarkup(_ markup: PaperMarkup) {
        isApplyingMarkup = true
        lastMarkup = markup
        markupController.markup = markup
        lastMarkup = markupController.markup ?? markup
        isApplyingMarkup = false
        updateControls()
    }

    private func updateControls() {
        undoButton?.isEnabled = annotationUndoManager.canUndo
        clearButton?.isEnabled = markupController.markup.map { !$0.contentsRenderFrame.isEmpty } ?? false
    }

    isolated deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        for observer in undoObservers { NotificationCenter.default.removeObserver(observer) }
    }
}

/// PaperKit delivers canvas edits from its out-of-process view extension over
/// XPC rather than AppKit's local event cycle, so `UndoManager`'s default
/// `groupsByEvent` leaves undo groups open across strokes and collapses
/// multiple edits into one undo step. Explicit grouping isolates every edit
/// while still auto-wrapping any unexpected direct `registerUndo` calls so
/// they cannot throw when `groupingLevel == 0`.
private final class AnnotationUndoManager: UndoManager {
    override init() {
        super.init()
        groupsByEvent = false
    }

    override func registerUndo(withTarget target: Any, selector: Selector, object anObject: Any?) {
        let needsGroup = groupingLevel == 0
        if needsGroup { beginUndoGrouping() }
        super.registerUndo(withTarget: target, selector: selector, object: anObject)
        if needsGroup { endUndoGrouping() }
    }
}

/// Escape must close the drawing tools even after a PaperKit tool is picked:
/// the tool picker shows its pen and color options in a popover or floating
/// panel, so the key event's window is not the overlay's own window.
@MainActor
enum InkEscapePolicy {
    static func overlayOwnsKeyEvent(in eventWindow: NSWindow?, overlayWindow: NSWindow) -> Bool {
        var candidate = eventWindow
        while let window = candidate {
            if window === overlayWindow { return true }
            // A sheet owns its own Escape (Cancel); never dismiss ink under it.
            if window.isSheet { return false }
            if let parent = window.parent {
                candidate = parent
            } else {
                // Unparented popover/palette panels from the tool picker.
                return window is NSPanel && overlayWindow.isMainWindow
            }
        }
        return false
    }
}

@MainActor
private final class InkAnnotationView: NSView, NSMenuItemValidation {
    var annotationUndoManager: UndoManager?
    var onLayout: ((CGRect) -> Void)?
    var onWindowChange: ((NSWindow?) -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?(window)
    }

    override var undoManager: UndoManager? { annotationUndoManager }
    @objc func undo(_ sender: Any?) { onUndo?() }
    @objc func redo(_ sender: Any?) { onRedo?() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): annotationUndoManager?.canUndo == true
        case #selector(redo(_:)): annotationUndoManager?.canRedo == true
        default: true
        }
    }

    override func layout() {
        onLayout?(bounds)
        super.layout()
    }
}

/// The normalized remote canvas is click-through. Only its undo/clear buttons
/// participate in hit testing; the paired iPad remains the drawing authority.
@MainActor
final class RemoteInkOverlayViewController: NSViewController {
    let model: RemoteInkModel
    private let canvas = RemoteInkCanvasNSView()
    private var controls: NSView?
    private lazy var observation = PilotObservation(owner: self) { $0.refresh() }

    init(model: RemoteInkModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = InkPassThroughView()
        canvas.model = model
        canvas.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(canvas)
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: view.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let row = NSStackView(views: [
            CaptureActionButton(CapturePaneAction(title: "Undo last Copilot stroke", symbol: "arrow.uturn.backward", perform: { [weak self] in self?.model.undo() }), iconOnly: true),
            CaptureActionButton(CapturePaneAction(title: "Clear Copilot annotations", symbol: "trash", perform: { [weak self] in self?.model.clear() }), iconOnly: true),
        ])
        row.spacing = 5
        let backdrop = inkControlsBackdrop(row)
        view.addSubview(backdrop)
        NSLayoutConstraint.activate([
            backdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
        ])
        controls = backdrop
        observation.start()
    }

    private func refresh() {
        _ = model.changeID
        controls?.isHidden = !model.hasInk
        canvas.needsDisplay = true
    }
}

@MainActor
private final class InkPassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let target = super.hitTest(point)
        return target === self ? nil : target
    }
}

@MainActor
private func inkControlsBackdrop(_ controls: NSView) -> NSView {
    let backdrop = NSVisualEffectView()
    backdrop.material = .hudWindow
    backdrop.blendingMode = .withinWindow
    backdrop.state = .active
    backdrop.wantsLayer = true
    backdrop.layer?.cornerRadius = 16
    backdrop.translatesAutoresizingMaskIntoConstraints = false
    controls.translatesAutoresizingMaskIntoConstraints = false
    backdrop.addSubview(controls)
    NSLayoutConstraint.activate([
        controls.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 8),
        controls.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -8),
        controls.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 8),
        controls.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -8),
    ])
    return backdrop
}

final class RemoteInkCanvasNSView: NSView {
    weak var model: RemoteInkModel?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let model else { return }

        for stroke in model.strokes {
            guard let start = stroke.points.first else { continue }
            let first = denormalize(start)
            let width = max(1.5, stroke.width * min(bounds.width, bounds.height))
            if stroke.points.allSatisfy({ $0 == start }) {
                stroke.color.setFill()
                NSBezierPath(ovalIn: CGRect(x: first.x - width / 2, y: first.y - width / 2,
                                            width: width, height: width)).fill()
                continue
            }
            let path = NSBezierPath()
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round

            path.move(to: first)
            for point in stroke.points.dropFirst() {
                path.line(to: denormalize(point))
            }
            stroke.color.setStroke()
            path.stroke()
        }
    }

    private func denormalize(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * bounds.width, y: point.y * bounds.height)
    }
}
