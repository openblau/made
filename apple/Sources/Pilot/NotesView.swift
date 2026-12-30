import AppKit
import Observation
import SwiftData

enum NoteWordWrap: Int, CaseIterable {
    case eighty = 80
    case oneTwenty = 120
    case none = 0

    var title: String {
        switch self {
        case .eighty: "80 characters"
        case .oneTwenty: "120 characters"
        case .none: "None"
        }
    }

    var columnCount: Int? { self == .none ? nil : rawValue }
}

/// Native Notes presentation owns a small editor cache so switching recent
/// notes preserves caret, scroll and undo without retaining every text view.
@MainActor
final class NotesViewController: NSViewController, PilotPanePresenting, PilotPageToolbarProviding {
    let store: WorkspaceStore
    private let defaults: UserDefaults
    private let canvas = NotesCanvasView()
    private let centerControls = PilotToolbarGroups()
    private let toolbarActions = PilotToolbarGroups(trailingActions: true)
    private let wordWrapPopup = NSPopUpButton()
    var pageToolbarView: NSView { centerControls }
    var pageToolbarTrailingView: NSView? { loadViewIfNeeded(); return toolbarActions }
    /// Titles shown by the tab control, keyed by note.
    private var tabTitles: [UUID: String] = [:]
    /// Drag to reorder, or right-click to rename, move, or close a note.
    private lazy var tabControl = PilotSegmentedControl<UUID>(
        "Notes", selection: UUID(), options: [],
        title: { [weak self] id in self?.tabTitles[id] ?? "" },
        controlSize: .large, liftsOnPress: false
    ) { [weak self] id in self?.selectNote(id) }
    private var editors: [UUID: NoteTextView] = [:]
    private var recentEditors: [UUID] = []
    private var currentNoteID: UUID?
    private var pendingSave: DispatchWorkItem?
    private var hasUnsavedChanges = false
    private var toastDismiss: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var observationGeneration = 0
    private let localEditSuppression = LocalEditSuppression()
    private var presentationActive = true
    private var presentedCloseID: UUID?
    private var closeAlert: NSAlert?
    private var lastZoom: Double = 0

    init(store: WorkspaceStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = canvas
        canvas.newNoteButton.target = self
        canvas.newNoteButton.action = #selector(addNote)
        tabControl.setAccessibilityIdentifier("notes.tabs")
        tabControl.onClose = { [weak self] id in self?.closeNote(id) }
        tabControl.menuItems = { [weak self] id in self?.tabMenuItems(id) ?? [] }
        canvas.tabDocument.install(tabControl) { [weak self] id, before in
            guard let self else { return }
            if let before {
                store.moveNote(id, before: before)
            } else {
                store.moveNoteToEnd(id)
            }
            refresh()
            canvas.layoutSubtreeIfNeeded()
            canvas.scrollTabToVisible(tabControl.options.firstIndex(of: id))
        }
        canvas.emptyCreateButton.target = self
        canvas.emptyCreateButton.action = #selector(addNote)
        wordWrapPopup.applyPilotGlassStyle()
        wordWrapPopup.controlSize = .large
        wordWrapPopup.setAccessibilityLabel("Word Wrap")
        wordWrapPopup.setAccessibilityIdentifier("notes.word-wrap")
        wordWrapPopup.toolTip = "Word Wrap"
        toolbarActions.addArrangedSubview(wordWrapPopup)
        wordWrapPopup.target = self
        wordWrapPopup.action = #selector(changeWordWrap)
        for option in NoteWordWrap.allCases {
            wordWrapPopup.addItem(withTitle: "Word Wrap · " + option.title)
            wordWrapPopup.lastItem?.tag = option.rawValue
        }
        installNotifications()
        refresh()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        presentationActive = true
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        presentPendingClose()
    }

    override func viewWillDisappear() {
        commitPendingEdits()
        flushPendingSave()
        presentationActive = false
        observationGeneration += 1
        dismissPendingClose()
        toastDismiss?.cancel()
        canvas.toast.isHidden = true
        super.viewWillDisappear()
    }

    isolated deinit {
        commitPendingEdits()
        flushPendingSave()
        dismissPendingClose()
        toastDismiss?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        presentationActive = isActive
        if isActive {
            refresh()
        } else {
            observationGeneration += 1
            commitPendingEdits()
            flushPendingSave()
            dismissPendingClose()
            toastDismiss?.cancel()
            canvas.toast.isHidden = true
        }
    }

    func refresh() {
        guard isViewLoaded else { return }
        let notes = store.notes
        updateTabs(notes)
        updateEditor(notes)
        updatePreferences()
        presentPendingClose()
        observeChanges()
    }

    /// End IME composition at an explicit navigation or quit boundary. Marked
    /// text does not emit `textDidChange` until committed. Keep this separate
    /// from the debounce save, which must never interrupt ongoing composition.
    func commitPendingEdits() {
        for (id, editor) in editors where editor.textView.hasMarkedText() {
            editor.textView.unmarkText()
            // During teardown the editor's weak callback may no longer reach
            // this controller. Copy the final text before saving in that case.
            if let note = store.notes.first(where: { $0.id == id }), note.body != editor.textView.string {
                note.body = editor.textView.string
                hasUnsavedChanges = true
            }
        }
    }

    /// Save failures retain the dirty flag so a later lifecycle flush retries.
    func flushPendingSave() {
        pendingSave?.cancel()
        pendingSave = nil
        guard hasUnsavedChanges else { return }
        if store.modelContext.saveReporting(operation: "Saving note") { hasUnsavedChanges = false }
    }

    func closeSelectedNote() {
        commitPendingEdits()
        guard let note = store.selectedNote else { return }
        store.requestCloseNote(note)
        refresh()
    }

    private func installNotifications() {
        let center = NotificationCenter.default
        for name in [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.commitPendingEdits()
                    self?.flushPendingSave()
                }
            })
        }
        observers.append(center.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePreferences() }
        })
        observers.append(center.addObserver(
            forName: .cockpitUIZoomDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePreferences() }
        })
        observers.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard let self, window === self.view.window else { return }
                self.commitPendingEdits()
                self.flushPendingSave()
            }
        })
    }

    private func observeChanges() {
        observationGeneration += 1
        let generation = observationGeneration
        guard presentationActive else { return }
        let suppression = localEditSuppression
        withObservationTracking {
            _ = store.selectedNoteID
            _ = store.notePendingClose?.id
            for note in store.notes {
                _ = note.id
                _ = note.sortOrder
                _ = note.displayTitle
            }
        } onChange: { [weak self] in
            if suppression.consumeIfSuppressing() { return }
            Task { @MainActor [weak self] in
                guard let self, self.presentationActive,
                      self.observationGeneration == generation else { return }
                self.refresh()
            }
        }
    }

    private func updateActiveNoteTabTitle(_ note: Note) {
        let title = note.displayTitle
        guard tabTitles[note.id] != title else { return }
        tabTitles[note.id] = title
        tabControl.refresh()
        canvas.setTabTitles(tabControl.options.compactMap { tabTitles[$0] })
    }

    private func updateTabs(_ notes: [Note]) {
        let ids = notes.map(\.id)
        for id in Array(editors.keys) where !ids.contains(id) {
            editors.removeValue(forKey: id)
            recentEditors.removeAll { $0 == id }
        }
        let titles = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.displayTitle) })
        let titlesChanged = titles != tabTitles
        tabTitles = titles
        if tabControl.options != ids {
            tabControl.options = ids
        } else if titlesChanged {
            tabControl.refresh()
        }
        if let selected = store.selectedNoteID, tabControl.selection != selected {
            tabControl.selection = selected
        }
        canvas.setTabTitles(ids.compactMap { titles[$0] })
    }

    private func closeNote(_ id: UUID) {
        guard let note = store.notes.first(where: { $0.id == id }) else { return }
        commitPendingEdits()
        store.requestCloseNote(note)
        refresh()
    }

    private func tabMenuItems(_ id: UUID) -> [PilotSegmentedMenuItem] {
        let ids = tabControl.options
        guard let index = ids.firstIndex(of: id) else { return [] }
        return [
            PilotSegmentedMenuItem("Rename Note…") { [weak self] in self?.editTitle(id) },
            PilotSegmentedMenuItem("Move Left", isEnabled: index > 0) { [weak self] in
                self?.store.moveNote(id, before: ids[index - 1])
                self?.refresh()
            },
            PilotSegmentedMenuItem("Move Right", isEnabled: index < ids.count - 1) { [weak self] in
                self?.store.moveNote(ids[index + 1], before: id)
                self?.refresh()
            },
            PilotSegmentedMenuItem("Close Note", isDestructive: true) { [weak self] in self?.closeNote(id) },
        ]
    }

    private func selectNote(_ id: UUID) {
        commitPendingEdits()
        flushPendingSave()
        store.selectedNoteID = id
        refresh()
        if let editor = editors[id] { view.window?.makeFirstResponder(editor.textView) }
        canvas.layoutSubtreeIfNeeded()
        canvas.scrollTabToVisible(tabControl.options.firstIndex(of: id))
    }

    /// Titles are derived from the first content line. Rename edits that line
    /// in place, preserving the editor's masking and undo instead of creating
    /// a second title field or exposing a secret in another dialog.
    private func editTitle(_ id: UUID) {
        selectNote(id)
        guard let textView = editors[id]?.textView else { return }
        let source = textView.string as NSString
        var offset = 0
        var selection = NSRange(location: 0, length: 0)
        while offset < source.length {
            let range = source.lineRange(for: NSRange(location: offset, length: 0))
            let line = source.substring(with: range)
            if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                selection = NSRange(location: range.location,
                                    length: (line.trimmingCharacters(in: .newlines) as NSString).length)
                break
            }
            offset = NSMaxRange(range)
        }
        textView.setSelectedRange(selection)
        textView.scrollRangeToVisible(selection)
    }

    private func updateEditor(_ notes: [Note]) {
        let selected = notes.first { $0.id == store.selectedNoteID }
        if selected?.id != currentNoteID {
            commitPendingEdits()
            flushPendingSave()
            canvas.setEditor(nil)
            currentNoteID = selected?.id
        }
        guard let note = selected else {
            canvas.setEditor(nil)
            return
        }
        let editor: NoteTextView
        if let existing = editors[note.id] {
            editor = existing
        } else {
            editor = NoteTextView(
                text: note.body, fontSize: fontSize, wordWrapColumns: selectedWordWrap.columnCount,
                onChange: { [weak self, weak note] text in
                    guard let self, let note, note.modelContext != nil else { return }
                    let suppressedSelfEcho = self.localEditSuppression.whileSuppressing {
                        note.body = text
                    }
                    self.hasUnsavedChanges = true
                    self.scheduleSave()
                    self.updateActiveNoteTabTitle(note)
                    if suppressedSelfEcho {
                        self.observeChanges()
                    }
                },
                onCopySecret: { [weak self] in self?.flashCopiedToast() }
            )
            editors[note.id] = editor
        }
        editor.update(text: note.body, fontSize: fontSize, wordWrapColumns: selectedWordWrap.columnCount)
        canvas.setEditor(editor)
        recentEditors.removeAll { $0 == note.id }
        recentEditors.append(note.id)
        while recentEditors.count > 4 { editors.removeValue(forKey: recentEditors.removeFirst()) }
    }

    private var zoom: Double {
        if defaults === UserDefaults.standard { return PilotUIZoomController.shared.factor }
        let value = defaults.double(forKey: "ui.zoom")
        return UIZoomLadder.normalized(value)
    }

    private var fontSize: CGFloat { 13 * zoom }

    private var selectedWordWrap: NoteWordWrap {
        guard defaults.object(forKey: "notes.wordWrap") != nil else { return .eighty }
        return NoteWordWrap(rawValue: defaults.integer(forKey: "notes.wordWrap")) ?? .eighty
    }

    private func updatePreferences() {
        guard isViewLoaded else { return }
        if wordWrapPopup.selectedTag() != selectedWordWrap.rawValue {
            wordWrapPopup.selectItem(withTag: selectedWordWrap.rawValue)
        }
        wordWrapPopup.setAccessibilityValue(selectedWordWrap.title)
        for editor in editors.values {
            editor.update(fontSize: fontSize, wordWrapColumns: selectedWordWrap.columnCount)
        }
        if lastZoom != zoom {
            lastZoom = zoom
            canvas.applyZoom(zoom)
        }
    }

    @objc private func addNote() {
        flushPendingSave()
        let note = store.addNote()
        selectNote(note.id)
    }

    @objc private func changeWordWrap() {
        defaults.set(wordWrapPopup.selectedTag(), forKey: "notes.wordWrap")
        updatePreferences()
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushPendingSave() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func flashCopiedToast() {
        guard presentationActive else { return }
        toastDismiss?.cancel()
        PilotMotion.present(canvas.toast)
        NSAccessibility.post(element: canvas.toastLabel, notification: .announcementRequested,
                             userInfo: [.announcement: "Copied", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            PilotMotion.dismiss(self.canvas.toast)
        }
        toastDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func presentPendingClose() {
        guard presentationActive, presentedCloseID == nil, let note = store.notePendingClose,
              let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Delete Note?"
        alert.informativeText = "“\(note.displayTitle)” will be permanently deleted. This can’t be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete Note")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.keyEquivalent = ""
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        presentedCloseID = note.id
        closeAlert = alert
        alert.beginSheetModal(for: window) { [weak self, weak note] response in
            guard let self else { return }
            self.presentedCloseID = nil
            self.closeAlert = nil
            if let note, self.store.notePendingClose?.id == note.id {
                if response == .alertFirstButtonReturn {
                    self.flushPendingSave()
                    self.store.deleteNote(note)
                }
                self.store.notePendingClose = nil
            }
            self.refresh()
        }
    }

    private func dismissPendingClose() {
        guard let alert = closeAlert else { return }
        if store.notePendingClose?.id == presentedCloseID { store.notePendingClose = nil }
        if let window = alert.window.sheetParent { window.endSheet(alert.window, returnCode: .cancel) }
        closeAlert = nil
        presentedCloseID = nil
    }
}

/// Direct TextKit host shared by Notes and native screenshot/test fixtures.
@MainActor
final class NoteTextView: NSView, NSTextViewDelegate {
    let scrollView: NSScrollView
    let textView: MultiCursorTextView
    let styler: MarkdownStyler
    let maskController = EnvMaskController()
    let editingUndoManager = UndoManager()
    private let onChange: (String) -> Void
    private var appliedWrap: WrapSettings
    private var lastStyledAppearance: NSAppearance.Name?

    struct WrapSettings: Equatable {
        let columns: Int?
        let fontSize: CGFloat
    }

    init(text: String, fontSize: CGFloat, wordWrapColumns: Int?,
         onChange: @escaping (String) -> Void = { _ in }, onCopySecret: @escaping () -> Void = {}) {
        let scrollView = MultiCursorTextView.scrollableTextView()
        self.scrollView = scrollView
        // NSTextView.scrollableTextView constructs an instance of its receiver.
        self.textView = scrollView.documentView as! MultiCursorTextView
        self.styler = MarkdownStyler(baseSize: fontSize)
        self.appliedWrap = WrapSettings(columns: wordWrapColumns, fontSize: fontSize)
        self.onChange = onChange
        super.init(frame: .zero)
        addSubview(scrollView)
        textView.delegate = self
        textView.allowsUndo = true
        textView.isRichText = true
        textView.usesFontPanel = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.textContainerInset = NSSize(
            width: LiquidGlassMetrics.Spacing.xLarge - (textView.textContainer?.lineFragmentPadding ?? 0),
            height: PilotPageLayout.margin
        )
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.typingAttributes = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: NSColor.labelColor,
        ]
        textView.string = text
        textView.textStorage?.delegate = styler
        maskController.textView = textView
        textView.maskController = maskController
        textView.onCopySecret = onCopySecret
        textView.layoutManager?.delegate = maskController
        if let storage = textView.textStorage { styler.style(storage) }
        lastStyledAppearance = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        maskController.refresh(secretMatches: styler.secretMatches)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        textView.setAccessibilityLabel("Note text")
        textView.setAccessibilityIdentifier("notes.editor")
        applyWordWrap(forceLayout: false)
        DispatchQueue.main.async { [weak self] in self?.textView.settleAutomaticReflows() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let current = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        guard current != lastStyledAppearance else { return }
        lastStyledAppearance = current
        textView.needsDisplay = true
    }

    func update(text: String, fontSize: CGFloat, wordWrapColumns: Int?) {
        update(fontSize: fontSize, wordWrapColumns: wordWrapColumns)
        guard textView.string != text, !textView.hasMarkedText() else { return }
        textView.string = text
        textView.sizeToFit()
        maskController.refresh(secretMatches: styler.secretMatches)
    }

    func update(fontSize: CGFloat, wordWrapColumns: Int?) {
        if styler.baseSize != fontSize {
            styler.baseSize = fontSize
            textView.typingAttributes[.font] = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            if let storage = textView.textStorage { styler.style(storage) }
        }
        let wrap = WrapSettings(columns: wordWrapColumns, fontSize: fontSize)
        guard appliedWrap != wrap else { return }
        appliedWrap = wrap
        applyWordWrap(forceLayout: true)
    }

    private func applyWordWrap(forceLayout: Bool) {
        guard let container = textView.textContainer else { return }
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        if let columns = appliedWrap.columns {
            let font = NSFont.monospacedSystemFont(ofSize: appliedWrap.fontSize, weight: .regular)
            let characterWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
            container.containerSize = NSSize(
                width: ceil(characterWidth * CGFloat(columns)) + container.lineFragmentPadding * 2,
                height: .greatestFiniteMagnitude
            )
            textView.isHorizontallyResizable = false
            scrollView.hasHorizontalScroller = false
            textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: textView.frame.height))
        } else {
            container.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude
            )
            textView.isHorizontallyResizable = true
            textView.maxSize.width = .greatestFiniteMagnitude
            scrollView.hasHorizontalScroller = true
        }
        if forceLayout {
            textView.layoutManager?.ensureLayout(for: container)
            textView.sizeToFit()
        }
        textView.needsDisplay = true
    }

    func textDidChange(_ notification: Notification) {
        onChange(textView.string)
        maskController.refresh(secretMatches: styler.secretMatches)
        textView.applyAutomaticReflows()
    }

    func undoManager(for view: NSTextView) -> UndoManager? { editingUndoManager }

    func textViewDidChangeSelection(_ notification: Notification) {
        maskController.markerConcealer.refresh()
    }
}

/// Synchronizes `@Observable` self-echo suppression between `@MainActor` edits
/// to `note.body` and the `@Sendable` `withObservationTracking` `onChange` hook.
private final class LocalEditSuppression: @unchecked Sendable {
    private let lock = NSLock()
    private var suppressing = false
    private var suppressed = false

    func whileSuppressing(_ body: () -> Void) -> Bool {
        lock.withLock {
            suppressing = true
            suppressed = false
        }
        body()
        return lock.withLock {
            suppressing = false
            let triggered = suppressed
            suppressed = false
            return triggered
        }
    }

    func consumeIfSuppressing() -> Bool {
        lock.withLock {
            guard suppressing else { return false }
            suppressed = true
            return true
        }
    }
}

private final class NotesCanvasView: NSView {
    let tabScroll = NSScrollView()
    let tabDocument = NotesTabStrip()
    let newNoteButton = NSButton(title: "+", target: nil, action: nil)
    let editorContainer = RRBackgroundView()
    let emptyLabel = NSTextField(labelWithString: "No Note")
    let emptyCreateButton = NSButton(title: "New Note", target: nil, action: nil)
    let toast = NSVisualEffectView()
    let toastLabel = NSTextField(labelWithString: "✓ Copied")
    private var tabControl: NSView? { tabDocument.tabs }
    private var tabTitles: [String] = []
    private weak var editor: NSView?
    private var zoom = 1.0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        tabScroll.documentView = tabDocument
        editorContainer.fillColor = PilotPageCard.fillColor
        PilotPageCard.round(editorContainer)
        editorContainer.usesMaterial = true
        tabScroll.drawsBackground = false
        tabScroll.hasHorizontalScroller = true
        tabScroll.autohidesScrollers = true
        tabScroll.verticalScrollElasticity = .none
        newNoteButton.applyPilotGlassStyle()
        newNoteButton.borderShape = .circle
        newNoteButton.toolTip = "New Note"
        newNoteButton.setAccessibilityLabel("New Note")
        newNoteButton.setAccessibilityIdentifier("notes.new")
        emptyLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        emptyCreateButton.applyPilotGlassStyle()
        toast.material = .popover
        toast.blendingMode = .withinWindow
        toast.state = .active
        toast.wantsLayer = true
        toast.layer?.cornerRadius = 18
        toast.layer?.masksToBounds = true
        PilotSurfaceStroke.apply(to: toast.layer, cornerRadius: 18, appearance: effectiveAppearance)
        toast.isHidden = true
        toastLabel.alignment = .center
        toast.addSubview(toastLabel)
        [tabScroll, newNoteButton, editorContainer, emptyLabel, emptyCreateButton, toast]
            .forEach(addSubview)
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollerStyleChanged),
            name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        applyZoom(1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func scrollerStyleChanged() { needsLayout = true }

    /// Equal-width segments sized for the longest title, so a long strip
    /// scrolls instead of truncating every tab.
    func setTabTitles(_ titles: [String]) {
        guard titles != tabTitles else { return }
        tabTitles = titles
        needsLayout = true
    }

    func scrollTabToVisible(_ index: Int?) {
        guard let index, let tabControl, !tabTitles.isEmpty else { return }
        let width = tabControl.frame.width / CGFloat(tabTitles.count)
        tabDocument.scrollToVisible(NSRect(x: tabControl.frame.minX + width * CGFloat(index), y: tabControl.frame.minY,
                                           width: width, height: tabControl.frame.height))
    }

    private var segmentWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .large) * zoom)
        let widest = tabTitles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(220 * zoom, max(96 * zoom, widest + 48 * zoom))
    }

    func setEditor(_ editor: NSView?) {
        guard self.editor !== editor else { return }
        self.editor?.removeFromSuperview()
        self.editor = editor
        if let editor { editorContainer.addSubview(editor) }
        emptyLabel.isHidden = editor != nil
        emptyCreateButton.isHidden = editor != nil
        needsLayout = true
    }

    func applyZoom(_ zoom: Double) {
        self.zoom = zoom
        toastLabel.font = .systemFont(ofSize: 13 * zoom, weight: .semibold)
        newNoteButton.font = .systemFont(ofSize: 16 * zoom, weight: .medium)
        emptyLabel.font = .systemFont(ofSize: 20 * zoom, weight: .semibold)
        emptyCreateButton.font = .systemFont(ofSize: 13 * zoom)
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        PilotSurfaceStroke.apply(to: toast.layer, cornerRadius: 18, appearance: effectiveAppearance)
    }

    override func draw(_ dirtyRect: NSRect) {
        PilotPageLayout.backgroundColor.setFill()
        bounds.intersection(dirtyRect).fill()
    }

    override func layout() {
        super.layout()
        let margin = PilotPageLayout.listInsets.left
        let verticalMargin = PilotPageLayout.listInsets.top
        let gap = PilotPageLayout.controlGap
        let innerWidth = max(0, bounds.width - 2 * margin)
        let tabHeight = max(32, 30 * zoom)
        let buttonX = margin + max(0, innerWidth - tabHeight)
        let scrollWidth = max(0, buttonX - margin - gap)
        var x: CGFloat = 0
        if let tabControl {
            let width = segmentWidth * CGFloat(tabTitles.count)
            tabControl.isHidden = tabTitles.isEmpty
            tabControl.frame = NSRect(x: x, y: 4, width: width, height: tabHeight)
            x += width
        }
        let contentHeight = tabHeight + 8
        let stripHeight = NSScrollView.frameSize(
            forContentSize: NSSize(width: scrollWidth, height: contentHeight),
            horizontalScrollerClass: x + 2 > scrollWidth ? NSScroller.self : nil,
            verticalScrollerClass: nil, borderType: .noBorder,
            controlSize: tabScroll.horizontalScroller?.controlSize ?? .regular,
            scrollerStyle: tabScroll.scrollerStyle).height
        tabScroll.frame = NSRect(x: margin, y: verticalMargin - 4, width: scrollWidth, height: stripHeight)
        tabDocument.frame = NSRect(x: 0, y: 0, width: max(x + 2, scrollWidth), height: contentHeight)
        tabScroll.tile()
        newNoteButton.frame = NSRect(x: buttonX, y: verticalMargin, width: tabHeight, height: tabHeight)
        let editorY = tabScroll.frame.maxY + PilotPageLayout.sectionGap
        editorContainer.frame = NSRect(x: margin, y: editorY, width: innerWidth, height: max(0, bounds.height - editorY - verticalMargin))
        editor?.frame = editorContainer.bounds
        emptyLabel.sizeToFit()
        emptyLabel.frame.origin = NSPoint(x: (bounds.width - emptyLabel.frame.width) / 2,
                                         y: editorY + editorContainer.bounds.height / 2 - 30)
        emptyCreateButton.frame = NSRect(x: bounds.midX - 55 * zoom, y: emptyLabel.frame.maxY + 12,
                                        width: 110 * zoom, height: 32 * zoom)
        toast.frame = NSRect(x: bounds.midX - 65 * zoom, y: max(editorY, bounds.height - 68 * zoom),
                             width: 130 * zoom, height: 40 * zoom)
        toastLabel.frame = NSRect(x: 8, y: 10 * zoom, width: toast.bounds.width - 16, height: 22 * zoom)
    }
}

/// The scroll document owns the drop target, including the blank space after
/// the last segment. Only the originating strip can accept a note drag.
final class NotesTabStrip: NSView, NSDraggingSource {
    private static let dragType = NSPasteboard.PasteboardType("app.blau.pilot.note-tab")
    private(set) weak var tabs: PilotSegmentedControl<UUID>?
    private var onMove: ((UUID, UUID?) -> Void)?
    private let marker = NSView()

    override var isFlipped: Bool { true }

    func install(_ tabs: PilotSegmentedControl<UUID>, onMove: @escaping (UUID, UUID?) -> Void) {
        self.tabs?.removeFromSuperview()
        self.tabs = tabs
        self.onMove = onMove
        addSubview(tabs)
        tabs.control.onSegmentDrag = { [weak self] index, event in
            guard let self, let item = draggingItem(for: index) else { return }
            beginDraggingSession(with: [item], event: event, source: self)
        }
        registerForDraggedTypes([Self.dragType])
        marker.wantsLayer = true
        marker.layer?.cornerRadius = 1.5
    }

    func draggingItem(for index: Int) -> NSDraggingItem? {
        guard let tabs, tabs.options.indices.contains(index), tabs.options.count > 1 else { return nil }
        let width = tabs.frame.width / CGFloat(tabs.options.count)
        let frame = NSRect(x: tabs.frame.minX + CGFloat(index) * width, y: tabs.frame.minY,
                           width: width, height: tabs.frame.height)
        // Glass snapshots can omit the label. Use the already masked title
        // for the preview and put only the stable ID on the drag pasteboard.
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: tabs.control.label(forSegment: index) ?? "", attributes: [
            .font: tabs.control.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
        let image = NSImage(size: frame.size, flipped: false) { bounds in
            let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1),
                                    xRadius: bounds.height / 2, yRadius: bounds.height / 2)
            NSColor.windowBackgroundColor.setFill()
            pill.fill()
            NSColor.separatorColor.setStroke()
            pill.stroke()
            label.draw(in: bounds.insetBy(dx: 12, dy: (bounds.height - ceil(label.size().height)) / 2))
            return true
        }
        let payload = NSPasteboardItem()
        payload.setString(tabs.options[index].uuidString, forType: Self.dragType)
        let item = NSDraggingItem(pasteboardWriter: payload)
        item.setDraggingFrame(frame, contents: image)
        return item
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    private func draggedID(_ sender: NSDraggingInfo) -> UUID? {
        guard sender.draggingSource as? NotesTabStrip === self,
              let value = sender.draggingPasteboard.string(forType: Self.dragType) else { return nil }
        return UUID(uuidString: value)
    }

    /// Nearest gap in the original order. Both gaps next to the dragged tab
    /// leave it in place. A tie at another tab's center moves past that tab.
    private func insertion(_ id: UUID, at x: CGFloat) -> (index: Int, x: CGFloat)? {
        guard let tabs, let source = tabs.options.firstIndex(of: id), tabs.frame.width > 0 else { return nil }
        let width = tabs.frame.width / CGFloat(tabs.options.count)
        let position = (x - tabs.frame.minX) / width
        let gap = source + Int((position - CGFloat(source)).rounded())
        let index = min(max(0, gap), tabs.options.count)
        guard index != source, index != source + 1 else { return nil }
        return (index, tabs.frame.minX + CGFloat(index) * width)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let id = draggedID(sender), let tabs else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        let visible = visibleRect
        let edge = min(24, visible.width / 4)
        if point.x < visible.minX + edge || point.x > visible.maxX - edge {
            let delta: CGFloat = point.x < visible.midX ? -12 : 12
            scrollToVisible(visible.offsetBy(dx: delta, dy: 0))
        }
        guard let gap = insertion(id, at: convert(sender.draggingLocation, from: nil).x) else {
            marker.removeFromSuperview()
            return []
        }
        if marker.superview == nil { addSubview(marker) }
        marker.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        marker.frame = NSRect(x: min(max(0, gap.x - 1.5), bounds.width - 3),
                              y: tabs.frame.minY, width: 3, height: tabs.frame.height)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { marker.removeFromSuperview() }
    override func draggingEnded(_ sender: NSDraggingInfo) { marker.removeFromSuperview() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        marker.removeFromSuperview()
        guard let id = draggedID(sender), let tabs, let onMove,
              let gap = insertion(id, at: convert(sender.draggingLocation, from: nil).x) else { return false }
        onMove(id, gap.index < tabs.options.count ? tabs.options[gap.index] : nil)
        return true
    }
}
