import AppKit
import SwiftData
import Testing
@testable import Pilot

@MainActor
@Suite("Native Notes", .serialized)
struct NativeNotesTests {
    @Test("Dropping tabs between notes or after the last note persists their order without switching editors")
    func dragReorder() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let first = store.addNote()
        first.body = "API_TOKEN=sensitive"
        let second = store.addNote()
        second.body = "Same title"
        let third = store.addNote()
        third.body = "Same title"
        store.selectedNoteID = second.id
        let controller = NotesViewController(store: store, defaults: fixture.defaults)
        let window = window(containing: controller.view)
        defer { window.close() }
        let strip = try #require(descendants(controller.view).compactMap { $0 as? NotesTabStrip }.first)
        let tabs = try #require(strip.tabs)
        let editor = try #require(descendants(controller.view).compactMap { $0 as? NoteTextView }.first)
        editor.textView.setSelectedRange(NSRange(location: 2, length: 3))
        let drag = NoteTabDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        let width = tabs.frame.width / 3
        func drop(_ index: Int, x: CGFloat) throws -> Bool {
            try drag.start(in: strip, index: index, x: x)
            return strip.performDragOperation(drag)
        }

        #expect(try !drop(0, x: width))
        #expect(try drop(0, x: 2 * width))
        #expect(tabs.options == [second.id, first.id, third.id])
        #expect(tabs.control.selectedSegment == 0)
        #expect(try drop(2, x: width / 2))
        #expect(tabs.options == [third.id, second.id, first.id])
        #expect(try drop(1, x: strip.bounds.maxX - 1))
        #expect(tabs.options == [third.id, first.id, second.id])
        #expect(tabs.control.selectedSegment == 2)
        #expect(store.selectedNoteID == second.id)
        #expect(editor.window === window)
        #expect(editor.textView.selectedRange() == NSRange(location: 2, length: 3))
        let saved = try ModelContext(fixture.container).fetch(FetchDescriptor<Note>(sortBy: [SortDescriptor(\.sortOrder)]))
        #expect(saved.map(\.id) == tabs.options)
    }

    @Test("A drag scrolls an overflowing strip, and cancellation or a foreign source leaves the order alone")
    func dragOverflowAndCancellation() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let ids = (0..<8).map { _ in fixture.store.addNote().id }
        let controller = NotesViewController(store: fixture.store, defaults: fixture.defaults)
        let window = window(containing: controller.view)
        defer { window.close() }
        window.setContentSize(NSSize(width: 320, height: 600))
        controller.view.layoutSubtreeIfNeeded()
        let strip = try #require(descendants(controller.view).compactMap { $0 as? NotesTabStrip }.first)
        let drag = NoteTabDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        strip.scroll(.zero)
        try drag.start(in: strip, index: 0, x: strip.visibleRect.maxX - 2)
        #expect(strip.draggingEntered(drag) == .move)
        #expect(strip.visibleRect.minX > 0)
        #expect(strip.subviews.count == 2)
        strip.draggingExited(drag)
        #expect(strip.subviews.count == 1)
        drag.draggingSource = nil
        #expect(strip.draggingEntered(drag).isEmpty)
        #expect(!strip.performDragOperation(drag))
        #expect(fixture.store.notes.map(\.id) == ids)
    }

    @Test("Mouse movement starts a single drag for active or inactive tabs while clicks still select")
    func tabPressTracking() throws {
        let tabs = PilotSegmentedControl("Notes", selection: 0, options: [0, 1], title: String.init,
                                         liftsOnPress: false) { _ in }
        let window = window(containing: tabs)
        defer { window.close() }
        let control = tabs.control
        var drags: [Int] = []
        control.onSegmentDrag = { index, _ in drags.append(index) }
        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: control.convert(NSPoint(x: x, y: control.bounds.midY), to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        for x in [control.bounds.width * 0.25, control.bounds.width * 0.75] {
            control.mouseDown(with: try event(.leftMouseDown, x))
            control.mouseDragged(with: try event(.leftMouseDragged, x + 6))
            control.mouseUp(with: try event(.leftMouseUp, x + 6))
        }
        #expect(drags == [0, 1])
        #expect(tabs.selection == 0)
        let x = control.bounds.width * 0.75
        control.mouseDown(with: try event(.leftMouseDown, x))
        control.mouseDragged(with: try event(.leftMouseDragged, x + 1))
        control.mouseUp(with: try event(.leftMouseUp, x + 1))
        #expect(tabs.selection == 1)
        #expect(drags == [0, 1])
    }

    @Test("Overflowing Notes tabs preserve their full height and keep New Note outside the scroll area",
           arguments: [NSScroller.Style.legacy, .overlay], [1.0, 2.0])
    func overflowingTabs(style: NSScroller.Style, zoom: Double) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.defaults.set(zoom, forKey: "ui.zoom")
        for index in 1...8 { fixture.store.addNote().body = "Development note \(index)" }
        let controller = NotesViewController(store: fixture.store, defaults: fixture.defaults)
        let window = window(containing: controller.view)
        defer { window.close() }
        let button = try #require(descendants(controller.view).compactMap { $0 as? NSButton }
            .first { $0.accessibilityIdentifier() == "notes.new" })
        let scroll = try #require(descendants(controller.view).compactMap { $0 as? NSScrollView }
            .first { $0.hasHorizontalScroller && $0.documentView is NSTextView == false })
        let document = try #require(scroll.documentView)
        scroll.scrollerStyle = style
        for width in [1000.0, 320.0, 1000.0] {
            window.setContentSize(NSSize(width: width, height: 800))
            controller.view.needsLayout = true
            controller.view.layoutSubtreeIfNeeded()
            controller.view.layoutSubtreeIfNeeded()
            #expect(scroll.contentSize.height >= document.bounds.height - 1)
            #expect(!button.isDescendant(of: document))
            #expect(controller.view.bounds.contains(button.convert(button.bounds, to: controller.view)))
            let last = try #require(document.subviews.last)
            last.scrollToVisible(last.bounds)
            #expect(document.visibleRect.intersects(last.frame))
        }
    }

    @Test("The native editor publishes the final automatic reflow and undoes it as one edit")
    func editorReflowAndUndo() {
        var changes: [String] = []
        let editor = NoteTextView(
            text: "- [ ] alpha\n- [ ] beta", fontSize: 13, wordWrapColumns: 80,
            onChange: { changes.append($0) }
        )
        let window = window(containing: editor)
        defer { window.close() }
        editor.editingUndoManager.groupsByEvent = false
        editor.editingUndoManager.beginUndoGrouping()
        editor.textView.setSelectedRange(NSRange(location: 3, length: 1))
        editor.textView.insertText("x", replacementRange: NSRange(location: 3, length: 1))
        editor.editingUndoManager.endUndoGrouping()

        #expect(editor.textView.string == "- [ ] beta\n- [x] alpha")
        #expect(changes.last == editor.textView.string)
        editor.editingUndoManager.undo()
        #expect(editor.textView.string == "- [ ] alpha\n- [ ] beta")
        #expect(changes.last == editor.textView.string)
    }

    @Test("Identical model updates and wrapping changes preserve the caret and plaintext masking")
    func presentationDoesNotReplaceText() {
        let source = "API_TOKEN=secret-value\nOrdinary prose"
        let editor = NoteTextView(text: source, fontSize: 13, wordWrapColumns: 80)
        let window = window(containing: editor)
        defer { window.close() }
        editor.textView.setSelectedRange(NSRange(location: (source as NSString).length, length: 0))
        let selection = editor.textView.selectedRanges

        editor.update(text: source, fontSize: 15, wordWrapColumns: 120)

        #expect(editor.textView.string == source)
        #expect(editor.textView.selectedRanges == selection)
        #expect(editor.textView.accessibilityValue()?.contains("secret-value") == false)
        #expect(!editor.scrollView.hasHorizontalScroller)
        editor.update(fontSize: 15, wordWrapColumns: nil)
        #expect(editor.scrollView.hasHorizontalScroller)
        #expect(editor.textView.selectedRanges == selection)
    }

    @Test("Note scrollbars appear only on overflowing axes")
    func editorScrollbars() throws {
        let editor = NoteTextView(text: "Short note", fontSize: 13, wordWrapColumns: nil)
        let window = window(containing: editor)
        defer { window.close() }
        editor.scrollView.scrollerStyle = .legacy
        for (note, columns, horizontal, vertical) in [
            ("Short note", nil as Int?, false, false),
            (String(repeating: "A", count: 400), nil, true, false),
            (String(repeating: "Line\n", count: 160), 80, false, true),
            ("Short again", nil, false, false),
        ] {
            editor.update(text: note, fontSize: 13, wordWrapColumns: columns)
            let container = try #require(editor.textView.textContainer)
            editor.textView.layoutManager?.ensureLayout(for: container)
            editor.layoutSubtreeIfNeeded()
            editor.scrollView.tile()
            #expect((editor.scrollView.horizontalScroller?.isHidden == false && editor.scrollView.hasHorizontalScroller) == horizontal)
            #expect((editor.scrollView.verticalScroller?.isHidden == false) == vertical)
        }
    }

    @Test("Separate native editors have independent undo histories")
    func independentUndo() {
        let first = NoteTextView(text: "First", fontSize: 13, wordWrapColumns: 80)
        let second = NoteTextView(text: "Second", fontSize: 13, wordWrapColumns: 80)
        let window = window(containing: first)
        defer { window.close() }
        first.editingUndoManager.groupsByEvent = false
        first.editingUndoManager.beginUndoGrouping()
        first.textView.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        first.editingUndoManager.endUndoGrouping()
        window.contentView = second

        #expect(first.editingUndoManager.canUndo)
        #expect(!second.editingUndoManager.canUndo)
        first.editingUndoManager.undo()
        #expect(first.textView.string == "First")
        #expect(second.textView.string == "Second")
    }

    @Test("Switching notes retains the recent editor and hiding Notes flushes its pending save")
    func controllerSwitchAndSave() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = fixture.store.addNote()
        first.body = "First"
        let second = fixture.store.addNote()
        second.body = "Second"
        _ = fixture.container.mainContext.saveReporting()
        fixture.store.selectedNoteID = first.id
        let controller = NotesViewController(store: fixture.store, defaults: fixture.defaults)
        let window = window(containing: controller.view)
        defer { window.close() }
        controller.refresh()
        let firstEditor = try #require(descendants(controller.view).compactMap { $0 as? NoteTextView }.first)
        firstEditor.textView.setSelectedRange(NSRange(location: 5, length: 0))
        firstEditor.textView.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        #expect(first.body == "First!")

        fixture.store.selectedNoteID = second.id
        controller.refresh()
        #expect(!fixture.container.mainContext.hasChanges)
        fixture.store.selectedNoteID = first.id
        controller.refresh()
        let restored = try #require(descendants(controller.view).compactMap { $0 as? NoteTextView }.first)
        #expect(restored === firstEditor)
        #expect(restored.textView.selectedRange().location == 6)
        restored.textView.insertText("?", replacementRange: NSRange(location: 6, length: 0))
        controller.updatePresentation(isActive: false, isSelected: false)
        #expect(first.body == "First!?")
        #expect(!fixture.container.mainContext.hasChanges)
        #expect(descendants(controller.view).allSatisfy {
            !NSStringFromClass(type(of: $0)).contains("NSHosting")
        })
    }

    @Test("Controller teardown flushes a pending note save and releases observation ownership")
    func controllerTeardownSaves() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let note = fixture.store.addNote()
        var controller: NotesViewController? = NotesViewController(store: fixture.store, defaults: fixture.defaults)
        let editor = try #require(controller.flatMap {
            descendants($0.view).compactMap { $0 as? NoteTextView }.first
        })
        editor.textView.insertText("Saved at teardown", replacementRange: NSRange(location: 0, length: 0))
        weak var weakController = controller

        controller = nil

        #expect(weakController == nil)
        #expect(note.body == "Saved at teardown")
        #expect(!fixture.container.mainContext.hasChanges)
    }

    @Test("Quit preflight commits marked text while the debounce save preserves active composition")
    func markedTextCommit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let note = fixture.store.addNote()
        let controller = NotesViewController(store: fixture.store, defaults: fixture.defaults)
        let window = window(containing: controller.view)
        defer { window.close() }
        let editor = try #require(descendants(controller.view).compactMap { $0 as? NoteTextView }.first)
        window.makeFirstResponder(editor.textView)
        editor.textView.setMarkedText(
            "日本語", selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        controller.flushPendingSave()
        #expect(editor.textView.hasMarkedText())
        #expect(note.body.isEmpty)

        controller.commitPendingEdits()
        #expect(!editor.textView.hasMarkedText())
        #expect(note.body == "日本語")
        #expect(fixture.container.mainContext.saveReporting(operation: "Saving Pilot before quit"))
        #expect(!fixture.container.mainContext.hasChanges)
    }

    @Test("Deleting an empty note through the native controller does not ask for confirmation")
    func emptyNoteClose() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let note = fixture.store.addNote()
        let controller = NotesViewController(store: fixture.store, defaults: fixture.defaults)
        _ = controller.view

        controller.closeSelectedNote()

        #expect(fixture.store.notes.allSatisfy { $0.id != note.id })
        #expect(fixture.store.notePendingClose == nil)
    }

    private func window(containing view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        if let editor = view as? NoteTextView { window.makeFirstResponder(editor.textView) }
        return window
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor
    private final class NoteTabDrag: NSObject, NSDraggingInfo {
        var draggingSource: Any?
        var draggingLocation: NSPoint = .zero
        let draggingPasteboard = NSPasteboard.withUniqueName()

        func start(in strip: NotesTabStrip, index: Int, x: CGFloat) throws {
            let item = try #require(strip.draggingItem(for: index))
            let payload = try #require(item.item as? NSPasteboardItem)
            #expect(payload.types == strip.registeredDraggedTypes)
            #expect(payload.string(forType: .string) == nil)
            draggingPasteboard.clearContents()
            #expect(draggingPasteboard.writeObjects([payload]))
            draggingSource = strip
            draggingLocation = strip.convert(NSPoint(x: x, y: strip.bounds.midY), to: nil)
        }

        var draggingDestinationWindow: NSWindow? { (draggingSource as? NSView)?.window }
        let draggingSourceOperationMask: NSDragOperation = .move
        let draggedImageLocation: NSPoint = .zero
        nonisolated var draggedImage: NSImage? { nil }
        let draggingSequenceNumber = 1
        var draggingFormation: NSDraggingFormation = .none
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        let springLoadingHighlight: NSSpringLoadingHighlight = .none
        func resetSpringLoading() {}
        func slideDraggedImage(to point: NSPoint) {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                    classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    @MainActor
    private struct Fixture {
        let container: ModelContainer
        let store: WorkspaceStore
        let defaults: UserDefaults
        let defaultsName: String

        init() throws {
            defaultsName = "app.blau.pilot.native-notes-tests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: defaultsName)!
            let schema = Schema(versionedSchema: PilotSchemaV4.self)
            container = try ModelContainer(
                for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            )
            store = WorkspaceStore(
                modelContext: container.mainContext,
                workspaceGroups: WorkspaceGroups(defaults: defaults), defaults: defaults
            )
        }

        func cleanUp() { defaults.removePersistentDomain(forName: defaultsName) }
    }
}
