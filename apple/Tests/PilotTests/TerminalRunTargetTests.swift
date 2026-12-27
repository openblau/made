import AppKit
import Darwin
import GhosttyKit
import Metal
import Testing
@testable import Pilot

@Suite("Terminal run targets", .serialized)
@MainActor
struct TerminalRunTargetTests {
    @Test func cpuSamplesUseOnlyTheIntervalAndExpire() async throws {
        let boot = "cpu load average\nus sy id 1m 5m 15m\n12 4 84 1 1 1\n"
        #expect(DroneCPUSamples.parse(boot + "15 16 69 1 1 1") == 31)
        #expect(DroneCPUSamples.parse(boot) == nil)
        #expect(DroneCPUSamples.parse(boot + "0 0 101 1 1 1") == nil)
        let drone = try LocalDrone(); defer { drone.shutDown() }
        let samples = DroneCPUSamples(), id = UUID()
        samples.request(id, endpoint: drone.endpoint)
        let limit = ContinuousClock.now + .seconds(8)
        while samples.percent(on: id) == nil, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(100)) }
        let percent = try #require(samples.percent(on: id))
        #expect((0...100).contains(percent))
        // Readings remain warm across normal background intervals and expire at 30s.
        #expect(samples.percent(on: id, now: .now + .seconds(16)) == percent)
        #expect(samples.percent(on: id, now: .now + .seconds(31)) == nil)
        samples.remove(id)
        #expect(samples.percent(on: id) == nil)
    }

    @Test("Local CPU stays cached across reopens instead of resetting to nil")
    func localCPUCachesAcrossReopens() async throws {
        let samples = DroneCPUSamples()
        let start = ContinuousClock.now
        #expect(samples.localPercent(now: start) == nil)
        // Let real CPU ticks accumulate before taking the second sample.
        try await Task.sleep(for: .milliseconds(50))
        let second = start + .seconds(1)
        let reading = try #require(samples.localPercent(now: second))
        #expect((0...100).contains(reading))
        // Opening the menu again 10s or 20s later keeps a cached reading instead of flashing empty.
        #expect(samples.localPercent(now: second + .seconds(10)) != nil)
        #expect(samples.localPercent(now: second + .seconds(20)) != nil)
        // Readings older than the lifetime without a fresh delta expire.
        #expect(samples.localPercent(now: second + .seconds(55)) == nil)
        samples.stop()
        #expect(samples.localPercent(now: second + .seconds(56)) == nil)
    }

    @Test("Local working terminal jobs stay cached when runtime or viewport snapshots are cold")
    func workingAgentTrackerHoldsCachedCountsAcrossColdReads() {
        var tracker = PersistentTerminalSession.WorkingAgentTracker()
        let t0 = ContinuousClock.now
        let runtimes: [String: PersistentTerminalSession.PaneRuntime] = [
            "pilot-a": .init(shellPID: 100, cursorVisible: true),
            "pilot-b": .init(shellPID: 200, cursorVisible: true),
        ]
        #expect(tracker.count(runtimes: nil, now: t0) { _, _ in nil } == 0)
        #expect(tracker.count(runtimes: runtimes, now: t0 + .seconds(1)) { name, _ in name == "pilot-a" } == 1)

        // Cold runtimeCache (nil) keeps the cached count while tmux refreshes.
        #expect(tracker.count(runtimes: nil, now: t0 + .seconds(10)) { _, _ in nil } == 1)
        // Cold contentsCache (detect returns nil) keeps that session's running state.
        #expect(tracker.count(runtimes: runtimes, now: t0 + .seconds(12)) { name, _ in name == "pilot-a" ? nil : false } == 1)
        // Closing a session or seeing the agent exit drops the count immediately.
        tracker.invalidate(sessionName: "pilot-a")
        #expect(tracker.count(runtimes: nil, now: t0 + .seconds(13)) { _, _ in nil } == 0)

        #expect(tracker.count(runtimes: runtimes, now: t0 + .seconds(14)) { name, _ in name == "pilot-b" } == 1)
        #expect(tracker.count(runtimes: runtimes, now: t0 + .seconds(15)) { _, _ in false } == 0)

        // Cached counts expire after the fallback lifetime if tmux stays unavailable.
        #expect(tracker.count(runtimes: runtimes, now: t0 + .seconds(16)) { name, _ in name == "pilot-b" } == 1)
        #expect(tracker.count(runtimes: nil, now: t0 + .seconds(50)) { _, _ in nil } == 0)
    }

    private func candidate(
        _ name: String, connected: Bool = true, status: DroneMachineStatus? = .idle, jobs: Int = 0, hasProject: Bool = false,
        project: TimeInterval? = nil, used: TimeInterval? = nil, rank: Int = .max
    ) -> DroneSmartCandidate {
        DroneSmartCandidate(id: UUID(), name: name, isConnected: connected, status: status, jobs: jobs, hasProject: hasProject,
                            lastUsedForProject: project.map(Date.init(timeIntervalSince1970:)),
                            lastUsed: used.map(Date.init(timeIntervalSince1970:)), fleetRank: rank)
    }

    @Test("Smart prefers a free Drone, then the project, then recent use, then speed")
    func smartOrdering() {
        func pick(_ candidates: DroneSmartCandidate...) -> String? {
            // The answer must not depend on registry order.
            let forward = DroneSmartCandidate.choose(from: candidates)
            #expect(forward == DroneSmartCandidate.choose(from: candidates.reversed()))
            return forward?.name
        }
        #expect(pick(candidate("busy", status: .busy, hasProject: true), candidate("free")) == "free")
        #expect(pick(candidate("synced", jobs: 2, hasProject: true), candidate("empty")) == "empty")
        #expect(pick(candidate("recent", jobs: 3, used: 900), candidate("lighter", jobs: 1)) == "lighter")
        #expect(pick(candidate("busy", status: .busy, jobs: 2), candidate("lighter", status: .busy, jobs: 1)) == "lighter")
        #expect(pick(candidate("recent", jobs: 1, used: 900), candidate("synced", jobs: 1, hasProject: true)) == "synced")
        #expect(pick(candidate("recent", used: 900), candidate("project", project: 10, used: 10)) == "project")
        #expect(pick(candidate("older", used: 5, rank: 0), candidate("newer", used: 9, rank: 4)) == "newer")
        #expect(pick(candidate("slow", rank: 3), candidate("fast", rank: 1)) == "fast")
        #expect(pick(candidate("b"), candidate("a")) == "a")
        // A worker without fleet heartbeats is usable, and a busy one is a last resort.
        #expect(pick(candidate("legacy", status: nil), candidate("syncing", status: .syncing)) == "legacy")
        #expect(pick(candidate("busy", status: .busy)) == "busy")
        #expect(pick(candidate("offline", connected: false), candidate("draining", status: .draining)) == nil)
    }

    @Test("Usage history is bounded and separates projects")
    func usageHistory() {
        var history = DroneUsageHistory()
        let drone = UUID()
        for index in 0..<(DroneUsageHistory.maximumProjects + 5) {
            history.record(droneID: drone, project: "/p/\(index)", at: Date(timeIntervalSince1970: Double(index)))
        }
        #expect(history.projects.count == DroneUsageHistory.maximumProjects)
        #expect(history.lastUsed(drone, project: "/p/0") == nil)
        #expect(history.lastUsed(drone, project: "/p/68") == Date(timeIntervalSince1970: 68))
        #expect(history.lastUsed(drone) == Date(timeIntervalSince1970: 68))
    }

    @Test("Choosing a Drone routes commands and leaves the terminal on this Mac")
    func routing() throws {
        let store = DroneStore.isolated(), pane = Pane(kind: .terminal)
        let folder = URL(fileURLWithPath: "/private/tmp/pilot-route-\(UUID().uuidString.prefix(8))")
        defer {
            try? FileManager.default.removeItem(at: folder)
            TerminalRunTargetStore.remove(paneID: pane.id)
        }
        let router = CommandRouter(folder: folder) { DroneRunTargets.decide(paneID: $0, root: $1, store: store) }
        try CommandRouteTools.install(in: folder)
        let mark = folder.appendingPathComponent("on/\(pane.id.uuidString.lowercased())").path
        #expect(pane.runTarget == .local)

        // Smart with nothing to choose from changes nothing.
        DroneRunTargets.select(.smart, for: pane, store: store, router: router)
        #expect(pane.runTarget == .local && !FileManager.default.fileExists(atPath: mark))

        let id = UUID()
        TerminalRunTargetStore.setRoute((id, "mini"), paneID: pane.id)
        router.setDestination("mini", paneID: pane.id)
        #expect(pane.runTarget == .drone(id) && pane.runTargetName == "mini" && pane.terminalDestination.kind == .local)
        // An absent Drone refuses; it never runs the command here instead.
        guard case .refused(let message) = DroneRunTargets.decide(paneID: pane.id, store: store, router: router) else {
            Issue.record("Expected a refusal")
            return
        }
        #expect(message.contains("mini isn't available"))

        DroneRunTargets.select(.local, for: pane, store: store, router: router)
        #expect(pane.runTarget == .local && !FileManager.default.fileExists(atPath: mark))
    }

    @Test("Moving a terminal parks the local session and starts a new Drone shell each time")
    func movingTerminal() async throws {
        let suite = "TerminalRunTargetTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let droneID = UUID()
        let provider = TerminalSessionProvider { _ in nil }
        let pane = Pane(kind: .terminal)
        #expect(pane.runTarget == .local)
        #expect(TerminalRunTargetStore.requestID(paneID: pane.id, defaults: defaults) == pane.id)
        let local = try #require(provider.session(for: pane) as? LocalTerminalSession)

        #expect(pane.moveTerminal(to: .drone(droneID: droneID, name: "mini"), provider: provider, defaults: defaults))
        #expect(pane.runTarget == .drone(droneID))
        #expect(pane.terminalDestination.droneName == "mini")
        #expect(TerminalRunTargetStore.hasParkedLocalSession(paneID: pane.id, defaults: defaults))
        #expect(provider.session(for: pane).identity.ownership.droneID == droneID)
        let first = TerminalRunTargetStore.requestID(paneID: pane.id, defaults: defaults)
        #expect(first != pane.id)

        pane.terminalRemoteSessionIDRaw = UUID().uuidString
        #expect(!pane.moveTerminal(to: .drone(droneID: droneID), provider: provider, defaults: defaults))
        #expect(pane.moveTerminal(to: .drone(droneID: UUID(), name: "other"), provider: provider, defaults: defaults))
        #expect(pane.terminalDestination.remoteSessionID == nil)
        #expect(TerminalRunTargetStore.hasParkedLocalSession(paneID: pane.id, defaults: defaults))
        #expect(TerminalRunTargetStore.requestID(paneID: pane.id, defaults: defaults) != first)

        #expect(pane.moveTerminal(to: .local, provider: provider, defaults: defaults))
        #expect(pane.runTarget == .local && pane.terminalDestinationRaw == nil)
        #expect(!TerminalRunTargetStore.hasParkedLocalSession(paneID: pane.id, defaults: defaults))
        let returned = try #require(provider.session(for: pane) as? LocalTerminalSession)
        #expect(returned.persistentSessionName == local.persistentSessionName)
    }

    @Test("The dropdown lists Local, Smart, then every Drone")
    func dropdownContents() throws {
        let store = DroneStore.isolated()
        _ = try store.addManual(name: "mini-a", host: "192.0.2.1", port: "7777")
        _ = try store.addManual(name: "mini-b", host: "192.0.2.2", port: "7777")
        var picked: TerminalRunTarget?
        let button = DroneRunTargetButton(store: store, workspace: { nil }, selection: { .local }, onPick: { picked = $0 })
        let list = button.list
        #expect(list.sections.map(\.title) == ["This Mac", "Automatic", "Offline"])
        #expect(list.rows.map(\.title) == ["Local", "Smart", "mini-a", "mini-b"])
        #expect(list.rows.map(\.isCurrent) == [true, false, false, false])
        #expect(list.rows.map(\.isEnabled) == [true, false, false, false])
        #expect(list.rows[1].note == "No Drone Available")
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 300, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(button)
        button.frame = NSRect(x: 10, y: 20, width: 100, height: 22)
        window.orderFront(nil)
        button.performClick(nil)
        let picker = try #require(button.popover?.contentViewController as? DroneRunTargetPicker)
        #expect(button.popover?.isShown == true && picker.rowViews.count == 4)
        #expect(picker.rowViews[0].accessibilityPerformPress())
        #expect(picked == .local && button.popover == nil)
        #expect(button.itemTitle(at: 0) == "Local")
    }

    @Test("Local combines working chat and terminal agents and ignores idle panes")
    func localJobs() {
        let chats = AgentChatRegistry(), store = DroneStore.isolated()
        let chat = chats.session(for: UUID(), workingDirectory: NSTemporaryDirectory())
        func count(terminals: Int) -> Int? {
            DroneRunTargetList(store: store, workspace: nil, current: .local, chats: chats, terminalJobs: terminals).rows[0].jobs
        }
        #expect(count(terminals: 0) == 0)
        chat.start()
        #expect(count(terminals: 2) == 3)
        chat.shutDown()
        #expect(count(terminals: 2) == 2)
    }

    private func sampleList(jobs: Int = 3) -> DroneRunTargetList {
        func drone(
            _ name: String, jobs: Int = 0, cpu: Int? = nil, status: DroneMachineStatus = .idle, connected: Bool = true
        ) -> DroneSmartCandidate {
            DroneSmartCandidate(id: Self.sampleIDs[name]!, name: name, isConnected: connected, status: status, jobs: jobs, cpu: cpu)
        }
        // Include a worker with no CPU sample alongside workers with telemetry.
        let first = drone("mini-m6-01", jobs: jobs, cpu: 40)
        return DroneRunTargetList(candidates: [
            first, drone("mini-m6-02", cpu: 0), drone("mini-m6-03", jobs: 12, cpu: 95),
            drone("mini-m6-04", status: .draining), drone("mini-m6-05", jobs: 2), drone("mini-m4-01", connected: false),
        ], localJobs: 0, current: .drone(first.id))
    }
    private static let sampleIDs = Dictionary(uniqueKeysWithValues: ["mini-m6-01", "mini-m6-02", "mini-m6-03", "mini-m6-04", "mini-m6-05", "mini-m4-01"]
        .map { ($0, UUID()) })

    @Test("Smart ranks by jobs while gauges show CPU and hide offline readings")
    func smartPreview() {
        let rows = sampleList().rows
        #expect(rows.map(\.jobs) == [0, nil, 3, 0, 12, 0, 2, nil])
        #expect(rows.map(\.cpu) == [nil, nil, 40, 0, 95, nil, nil, nil])
        #expect(rows[1].detail == "mini-m6-02")
        #expect(sampleList(jobs: 0).rows[1].detail == "mini-m6-01")
    }

    @Test("Typing filters the dropdown, and the arrows and Return choose")
    func dropdownKeyboard() throws {
        var (picked, dismissed, added, jobs): ([TerminalRunTarget], Int, Int, Int) = ([], 0, 0, 3)
        let picker = DroneRunTargetPicker(content: { sampleList(jobs: jobs) }, onPick: { picked.append($0) }, onAdd: { added += 1 })
        picker.onDismiss = { dismissed += 1 }
        _ = picker.view
        func press(_ selector: Selector) { #expect(picker.control(picker.field, textView: NSTextView(), doCommandBy: selector)) }
        func type(_ text: String) {
            picker.field.stringValue = text
            picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        func highlighted() -> String? { picker.rowViews.first(where: \.isHighlighted)?.row?.title }
        #expect(picker.rowViews.count == 8 && picker.headings.count == 4 && highlighted() == nil)
        #expect(picker.rowViews[0].accessibilityLabel() == "Local, 0 jobs running")
        #expect(picker.rowViews[3].toolTip == "0 jobs running, 0% CPU")
        #expect(picker.rowViews[7].toolTip == nil)
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(picked.isEmpty)

        // Drones that can't take a command are skipped.
        for name in ["Local", "Smart", "mini-m6-01", "mini-m6-02", "mini-m6-03", "mini-m6-05", nil, "Local"] {
            press(#selector(NSResponder.moveDown(_:)))
            #expect(highlighted() == name)
            #expect(picker.addRow.isHighlighted == (name == nil))
        }
        // A changed count redraws the row it is on and keeps the highlight.
        let row = picker.rowViews[2]
        jobs = 1
        picker.refresh()
        #expect(picker.rowViews[2] === row && row.row?.jobs == 1 && highlighted() == "Local")
        #expect(row.accessibilityLabel() == "mini-m6-01, 1 job running, 40% CPU")
        #expect(picker.rowViews[6].accessibilityLabel() == "mini-m6-05, 2 jobs running")

        let height = picker.preferredContentSize.height
        type("M6 03")
        #expect(picker.rowViews.map { $0.row?.title } == ["mini-m6-03"] && highlighted() == "mini-m6-03")
        #expect(picker.preferredContentSize.height < height)
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(picked == [.drone(try #require(Self.sampleIDs["mini-m6-03"]))] && dismissed == 1)
        type("nothing")
        #expect(picker.rowViews.isEmpty)
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(picked.count == 1)
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(dismissed == 2 && picker.addRow.accessibilityPerformPress() && added == 1)
        type("mini-m4")
        #expect(!picker.rowViews[0].accessibilityPerformPress() && picked.count == 1)
    }

    @Test("The dropdown draws in light and dark", arguments: [NSAppearance.Name.aqua, .darkAqua])
    func dropdownRenders(name: NSAppearance.Name) async throws {
        let picker = DroneRunTargetPicker(content: { sampleList() }, onPick: { _ in }, onAdd: {})
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 540),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: name)
        let popover = DroneRunTargetButton.popover(showing: picker)
        popover.animates = false
        defer { popover.close(); window.close() }
        window.orderFront(nil)
        let content = try #require(window.contentView)
        popover.show(relativeTo: NSRect(x: 150, y: 510, width: 100, height: 22), of: content, preferredEdge: .minY)
        picker.rowViews[3].isHighlighted = true

        // The popover shows the whole list, with the same margin on every side.
        let view = picker.view, insets = view.safeAreaInsets
        #expect(view.bounds.size == picker.preferredContentSize)
        #expect([insets.top, insets.left, insets.bottom, insets.right].allSatisfy { $0 == 0 })
        #expect(picker.addRow.frame.minX == view.bounds.maxX - picker.addRow.frame.maxX)
        #expect(picker.addRow.frame.minX == view.bounds.maxY - picker.addRow.frame.maxY)
        // Capture the laid-out picker against an opaque window. Capturing the
        // parent with its child popover adds transparent margins on CI displays.
        popover.close()
        popover.contentViewController = nil
        window.isOpaque = true
        window.backgroundColor = .windowBackgroundColor
        window.contentViewController = picker
        window.setContentSize(picker.preferredContentSize)
        window.center()
        let png = try await SnapshotCapture.png(window)
        Attachment.record(png, named: "run-target-dropdown-\(name.rawValue).png")
    }

    @Test("A copy's percentage changes in place, without moving anything", arguments: ["mini-m6-01", "Smart"])
    func percentageKeepsItsSpace(name: String) throws {
        let folder = NSTemporaryDirectory() + "pilot-\(UUID().uuidString)"
        let workspace = Workspace(name: "powder"); workspace.rootPath = folder
        let drone = "mini-\(UUID().uuidString.prefix(5))"
        let transfer = DroneTransferCenter.ID(droneID: UUID())
        let button = DroneRunTargetButton(store: .isolated(), workspace: { workspace }, selection: { name == "Smart" ? .smart : .drone(transfer.droneID) },
                                          droneID: { transfer.droneID }, droneName: { drone }, onPick: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); DroneTransferCenter.shared.finish(transfer) }
        window.contentView?.addSubview(button)
        var sample = ContinuousClock.now
        func show(_ percent: Int?) -> NSRect {
            let center = DroneTransferCenter.shared
            if let percent {
                if center.active[transfer] == nil { center.begin(transfer, kind: .project, root: folder, total: 100_000) {} }
                sample += .seconds(1)
                center.update(transfer, sent: percent * 1_000, total: 100_000, at: sample)
            } else { center.finish(transfer) }
            button.frame = NSRect(origin: NSPoint(x: 10, y: 20), size: button.intrinsicContentSize)
            button.layoutSubtreeIfNeeded()
            return button.percentage.frame
        }
        #expect(show(nil).width == 0 && button.percentage.isHidden)
        let idle = button.frame.width
        let place = show(3)
        let (width, item) = (button.frame.width, button.menu?.items.first)
        #expect(!button.percentage.isHidden && width > idle && width <= DroneRunTargetButton.maximumWidth)
        #expect(button.bounds.contains(place) && button.percentage.value == 3)
        for percent in [11, 48, 99, 27] {
            #expect(show(percent) == place && button.frame.width == width)
            #expect(button.menu?.items.first === item && button.percentage.value == percent)
        }
        #expect((button.accessibilityValue() as? String)?.hasSuffix("\(drone) · 27%") == true)
        // Clicking the number opens the menu too.
        #expect(button.hitTest(NSPoint(x: button.frame.minX + place.midX, y: button.frame.midY)) === button)
        _ = show(nil)
        #expect(button.percentage.isHidden && button.frame.width == idle)
    }

    @Test("A terminal's header names the Drone it runs on, right after the title")
    func headerBadge() async throws {
        let pane = Pane(kind: .terminal)
        defer { TerminalRunTargetStore.remove(paneID: pane.id) }
        let tab = PilotPaneTab(pane: pane, payload: WorkspacePaneDragPayload(
            paneID: pane.id, sourceWorkspaceID: UUID(), projectID: UUID(), sourceSurface: .main
        ))
        func label(_ id: String) throws -> NSTextField {
            @MainActor func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return try #require(all(tab).first { $0.accessibilityIdentifier() == id } as? NSTextField)
        }
        let (title, badge, status) = (try label("pane.title"), try label("pane.drone"), try label("pane.status"))
        func resize(_ width: CGFloat) {
            tab.frame = NSRect(x: 0, y: 0, width: width, height: PilotPaneTab.preferredHeight)
            tab.needsLayout = true
            tab.layoutSubtreeIfNeeded()
        }
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: tab) }
        tab.updateStatus(agentName: "Claude", isDirty: true)
        resize(460)
        #expect(badge.isHiddenOrHasHiddenAncestor)

        let route = (droneID: UUID(), name: "mini-m6-01")
        DroneRunTargets.apply(route, paneID: pane.id, router: CommandRouter { _, _ in .local })
        resize(460)
        #expect(!badge.isHiddenOrHasHiddenAncestor && badge.stringValue == "mini-m6-01")
        #expect(title.stringValue == pane.tabTitle && tab.accessibilityLabel()?.contains("mini-m6-01") == true)
        let gap = frame(badge).minX - frame(title).maxX
        #expect(gap > 0 && gap < 24, "The badge sits beside the title: \(gap)")
        #expect(!status.isHidden && frame(status).minX > frame(badge).maxX)
        let png = try await SnapshotCapture.png(tab)
        Attachment.record(png, named: "terminal-drone-badge.png")

        // In a narrow split the status goes first; the title stays whole.
        let whole = title.frame.width
        resize(260)
        #expect(status.isHidden && !badge.isHiddenOrHasHiddenAncestor && title.frame.width == whole)

        DroneRunTargets.apply(nil, paneID: pane.id, router: CommandRouter { _, _ in .local })
        #expect(badge.isHiddenOrHasHiddenAncestor)
    }

    @Test("The terminal toolbar asks for its full width even while its field is hidden")
    func toolbarRecoversItsField() throws {
        let toolbar = TerminalFastCommandToolbarView(pane: Pane(kind: .terminal))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 36))
        host.addSubview(toolbar)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        let narrow = toolbar.widthAnchor.constraint(equalToConstant: 110)
        NSLayoutConstraint.activate([narrow, toolbar.heightAnchor.constraint(equalToConstant: 36)])
        host.layoutSubtreeIfNeeded()
        let (field, target) = (toolbar.field, toolbar.target)
        // Where it runs has its own capsule beside the Fast Command's.
        try #require(toolbar.arrangedSubviews.count == 2)
        #expect(field.isDescendant(of: toolbar.arrangedSubviews[0]) && target.isDescendant(of: toolbar.arrangedSubviews[1]))
        #expect(field.isHidden && !target.isHidden && !target.showsTitle)
        narrow.isActive = false
        #expect(toolbar.fittingSize.width > 400)
        host.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        #expect(!field.isHidden && target.showsTitle)
    }

    @Test("The bridge carries bytes unchanged both ways and reports the far end closing")
    func bridgeRoundTrip() async throws {
        let bridge = try DroneSocketBridge()
        defer { bridge.close() }
        let path = bridge.path
        let directory = (path as NSString).deletingLastPathComponent
        let mode = try FileManager.default.attributesOfItem(atPath: directory)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        // Written before anything connects, so it must be held.
        let bytes = Data((0...255).map { UInt8($0) })
        bridge.write(bytes)
        let client = Process()
        let input = Pipe(), output = Pipe()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-U", path]
        client.standardInput = input
        client.standardOutput = output
        try client.run()
        #expect(try output.fileHandleForReading.read(upToCount: 256) == bytes)
        try input.fileHandleForWriting.write(contentsOf: bytes)
        #expect(await bridge.readInput() == bytes)
        #expect(!FileManager.default.fileExists(atPath: directory))
        client.terminate()
        #expect(await bridge.readInput() == nil)
        #expect(bridge.isClosed)
    }

    @Test("A Drone pane renders and drives a full-screen program at its own size")
    func liveRemoteSurface() async throws {
        guard MTLCreateSystemDefaultDevice() != nil, let tmux = PersistentTerminalSession.tmuxExecutablePath(),
              let app = GhosttyRuntime.shared.remoteApp else { return }
        let client = try TmuxDroneClient(tmux: tmux)
        defer { client.shutDown() }
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: client.droneID, name: "mini"))
        var surfaceView: GhosttyMetalView?
        let controller = DroneTerminalViewController(pane: pane, provider: provider, makeSurface: { command in
            surfaceView = GhosttyMetalView(app: app, pane: pane, remoteSocket: command)
            return surfaceView
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.orderBack(nil)
        defer { controller.closePane(); window.close() }
        controller.updatePresentation(isActive: true, isSelected: true)
        window.layoutIfNeeded()

        let view = try #require(surfaceView)
        let state = { @MainActor in
            let labels = controller.view.subviews.flatMap(\.subviews).compactMap { ($0 as? NSTextField)?.stringValue }
            let size = ghostty_surface_size(view.surface!)
            return "\(labels) surface \(size.columns)x\(size.rows) worker \(client.grid) \(Self.text(view).debugDescription)"
        }
        // The worker's screen was drawn before this surface connected.
        try await wait("shell prompt", state) { Self.text(view).contains("ready$") }
        let size = ghostty_surface_size(view.surface!)
        try await wait("remote grid", state) { client.grid.columns == size.columns && client.grid.rows == size.rows }

        view.insertText("less -X \(client.fixturePath)", replacementRange: NSRange(location: NSNotFound, length: 0))
        // Return goes around the surface, so wait for the typed text to land.
        // One unwrapped row shows that both ends agree on the width.
        try await wait("typed command", state) { Self.text(view).contains("ready$ less -X \(client.fixturePath)") }
        _ = await provider.session(for: pane).send(.enter)
        try await wait("first page", state) { Self.text(view).contains("line 1\n") }
        #expect(!Self.text(view).contains("line 400"))
        view.insertText("G", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait("last page", state) { Self.text(view).contains("line 400") }
        // Escape sequences are interpreted, never shown.
        #expect(!Self.text(view).contains("[?") && !Self.text(view).contains("\u{1B}"))

        window.setContentSize(NSSize(width: 520, height: 300))
        window.layoutIfNeeded()
        try await wait("resize", state) {
            let next = ghostty_surface_size(view.surface!)
            return next.columns < size.columns && client.grid.columns == next.columns && client.grid.rows == next.rows
        }
        #expect(pane.currentDirectory.isEmpty)
    }

    @Test("A Drone that denies terminals shows how to allow them, then its terminal once allowed")
    func deniedTerminal() async throws {
        guard MTLCreateSystemDefaultDevice() != nil, let tmux = PersistentTerminalSession.tmuxExecutablePath(),
              let app = GhosttyRuntime.shared.remoteApp else { return }
        let client = try TmuxDroneClient(tmux: tmux)
        defer { client.shutDown() }
        client.deniesTerminals = true
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: client.droneID, name: "mini"))
        var surfaceView: GhosttyMetalView?
        let command = DroneStore.autoPairCommand(token: "secret-token")
        let controller = DroneTerminalViewController(pane: pane, provider: provider, setupCommand: { command },
                                                     accessRetryInterval: .milliseconds(200), makeSurface: {
            surfaceView = GhosttyMetalView(app: app, pane: pane, remoteSocket: $0)
            return surfaceView
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.orderBack(nil)
        defer { controller.closePane(); window.close() }
        controller.updatePresentation(isActive: true, isSelected: true)
        let help = { @MainActor in controller.view.subviews.compactMap { $0 as? DroneTerminalAccessView }.first }
        try await wait("access help") { help() != nil }
        let view = try #require(surfaceView)
        // The local helper's "Last login" line must not pass for the Drone's.
        #expect(view.superview?.alphaValue == 0)
        for width in [760.0, 320] {
            window.setContentSize(NSSize(width: width, height: 420))
            window.layoutIfNeeded()
            let shown = try #require(help())
            #expect(controller.view.bounds.contains(shown.frame))
            #expect(abs(controller.view.bounds.width - width) < 1, "\(controller.view.bounds.width) for \(width)")
            let frames = shown.arrangedSubviews.map { $0.alignmentRect(forFrame: $0.frame) }
            #expect(frames.allSatisfy { shown.bounds.insetBy(dx: -1, dy: -1).contains($0) }, "\(frames) in \(shown.bounds)")
        }
        let text = try #require(help()).arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(text.contains { $0.hasSuffix("drone setup --yes --enroll ••••••") })
        #expect(!text.contains { $0.contains("secret-token") })
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        help()?.copyCommand(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == command)

        // Nobody clicks Reconnect: the pane notices by itself.
        client.deniesTerminals = false
        try await wait("terminal") { help() == nil && view.superview?.alphaValue == 1 && Self.text(view).contains("ready$") }
        #expect(!Self.text(view).contains("Last login"))
    }

    private static func text(_ view: GhosttyMetalView) -> String {
        guard let surface = view.surface else { return "" }
        let size = ghostty_surface_size(surface)
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                                          x: UInt32(max(1, size.columns) - 1), y: UInt32(max(1, size.rows) - 1)),
            rectangle: false
        )
        var result = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &result) else { return "" }
        defer { ghostty_surface_free_text(surface, &result) }
        return result.text.map { String(cString: $0) } ?? ""
    }

    private func wait(_ what: String, _ context: () -> String = { "" }, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what): \(context())")
                throw CancellationError()
            }
            GhosttyRuntime.shared.tick()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Stands in for a worker: a tmux client on a PTY whose output is recorded from
/// the start and replayed from the attach cursor, as `DroneTerminalEngine` does.
private final class TmuxDroneClient: DroneTerminalClient, @unchecked Sendable {
    let droneID = UUID()
    let fixturePath: String
    /// The worker's workspace folder. It holds one project.
    private let root: URL
    private let sessionID = UUID()
    private let tmux: String
    private let socket = "pilot-test-\(UUID().uuidString.prefix(8))"
    private let lock = NSLock()
    private var master: Int32 = -1
    private var records: [DroneOutputBody] = []
    private var handler: (@Sendable (DroneOutputBody) -> Bool)?
    private var next = Int.max
    private var storedGrid: (columns: UInt16, rows: UInt16) = (80, 24)
    private var storedDenial = false
    var deniesTerminals: Bool {
        get { lock.withLock { storedDenial } }
        set { lock.withLock { storedDenial = newValue } }
    }
    var grid: (columns: UInt16, rows: UInt16) { lock.withLock { storedGrid } }

    init(tmux: String) throws {
        self.tmux = tmux
        fixturePath = NSTemporaryDirectory() + socket + ".txt"
        try (1...400).map { "line \($0)" }.joined(separator: "\n").write(toFile: fixturePath, atomically: true, encoding: .utf8)
        root = URL(fileURLWithPath: NSTemporaryDirectory() + socket, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("orbit web"), withIntermediateDirectories: true)
        try run(["-f", "/dev/null", "new-session", "-d", "-s", "t", "-x", "80", "-y", "24", "-c", root.path,
                 "env PS1='ready$ ' /bin/sh",
                 ";", "set-option", "status", "off", ";", "set-option", "mouse", "on"])
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        var arguments = [tmux, "-L", socket, "attach-session", "-t", "t"].map { (text: String) in strdup(text) } + [nil]
        var environment = ["TERM=xterm-256color", "LANG=en_US.UTF-8", "HOME=\(NSHomeDirectory())"]
            .map { (text: String) in strdup(text) } + [nil]
        let child = forkpty(&master, nil, nil, &size)
        if child == 0 {
            // As in `DronePTY`: a blocked SIGWINCH would hide every resize.
            var unblocked = sigset_t()
            sigemptyset(&unblocked)
            sigprocmask(SIG_SETMASK, &unblocked, nil)
            execve(arguments[0], &arguments, &environment)
            _exit(127)
        }
        guard child > 0 else { throw POSIXError(.ECHILD) }
        Thread.detachNewThread { [self] in pump() }
    }

    func shutDown() {
        try? run(["kill-server"])
        try? FileManager.default.removeItem(atPath: fixturePath)
        try? FileManager.default.removeItem(at: root)
    }

    private func pump() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(master, &buffer, buffer.count)
            guard count > 0 else { return }
            lock.withLock {
                let offset = records.last.map { $0.offset + UInt64($0.data.count) } ?? 0
                records.append(DroneOutputBody(sequence: UInt64(records.count), offset: offset,
                                               data: Data(buffer[0..<count]), isFinal: false))
                deliverLocked()
            }
        }
    }

    private func deliverLocked() {
        guard let handler else { return }
        while next < records.count {
            _ = handler(records[next])
            next += 1
        }
    }

    private func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["-L", socket] + arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    func createTerminal(workingDirectory: String?, generation: UInt64, requestID: UUID) async throws -> UUID {
        if deniesTerminals { throw DroneRemoteTerminalError.remote(code: "unauthorized") }
        return sessionID
    }
    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws {}
    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws {
        lock.withLock { next = Int(cursor.sequence); deliverLocked() }
    }
    func setOutputHandler(_ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
                          for reference: DroneTerminalSessionReference) async {
        lock.withLock { self.handler = handler; next = Int.max }
    }
    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws {
        _ = data.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
    }
    func resize(columns: UInt16, rows: UInt16, for reference: DroneTerminalSessionReference) async throws {
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, UInt(TIOCSWINSZ), &size)
        lock.withLock { storedGrid = (columns, rows) }
    }
    func foregroundActivity(for reference: DroneTerminalSessionReference) async throws -> TerminalProcessActivity { .idle }
    func currentDirectory(for reference: DroneTerminalSessionReference) async throws -> String? { nil }
    func runFastCommand(_ command: String, for reference: DroneTerminalSessionReference) async throws {
        // The same tmux command as `DroneTmux.sendLiteralAndEnter`.
        try run(["send-keys", "-l", "-t", "t", "--", command, ";", "send-keys", "-t", "t", "Enter"])
    }
    func interrupt(_ reference: DroneTerminalSessionReference) async throws {}
    func detach(_ reference: DroneTerminalSessionReference) async throws {}
    func close(_ reference: DroneTerminalSessionReference) async throws {}
}
