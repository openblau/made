import Foundation
import SwiftData

/// A deleted pane's runtime, held by identifier rather than model so it stays
/// valid after the save. Dropped unperformed when the save fails (#438).
struct PaneRuntimeTeardown {
    let paneID: UUID
    let kind: PaneKind
    let terminalSession: (any PilotTerminalSession)?
    /// The local tmux session a pane left running when it moved to a Drone.
    let parkedLocalSessionName: String?

    @MainActor
    func perform(undo: ClosedPaneSnapshot? = nil, stack: ClosedPaneUndoStack = .shared) {
        // A placeholder may have started discovery while browsing device lists.
        PaneTriageStore.shared.remove(paneID)
        NewTabProbes.release(paneID: paneID, keeping: nil)
        let parked = undo.map { stack.park($0, teardown: self) } ?? false
        if let terminalSession {
            TerminalSessionProvider.shared.invalidate(paneID: paneID, session: terminalSession)
            if !parked { Task { _ = await terminalSession.close() } }
        }
        if !parked, let parkedLocalSessionName {
            Task { _ = await PersistentTerminalSession.closeSession(sessionName: parkedLocalSessionName) }
        }
        Pane.stopRuntimeResources(paneID: paneID, kind: kind, isDestructive: true)
    }
}

struct ClosedPaneSnapshot {
    let workspace: UUID
    let pane: UUID
    let directory: String
    let order: Int
    let destination: TerminalDestination
    let fastCommand: String
    let placeholder: UUID?

    @MainActor init?(pane: Pane, workspace: Workspace, placeholder: UUID?) {
        guard pane.kind == .terminal, !pane.isChoosingMode else { return nil }
        self.workspace = workspace.id
        self.pane = pane.id
        directory = pane.currentDirectory
        order = pane.sortOrder
        let runtime = pane.terminalSession.destination
        if runtime.kind == .drone {
            guard let drone = runtime.droneID, let id = runtime.remoteSessionID else { return nil }
            destination = .drone(droneID: drone, name: pane.terminalDestination.droneName, remoteSessionID: id)
        } else { destination = pane.terminalDestination }
        fastCommand = TerminalFastCommandStore.command(for: pane.id)
        self.placeholder = placeholder
    }
}

@MainActor
final class ClosedPaneUndoStack {
    static let shared = ClosedPaneUndoStack()
    static let preference = "terminal.close.undoSeconds"
    static func seconds(in defaults: UserDefaults = .standard) -> UInt16 {
        let value = defaults.object(forKey: preference) as? Int ?? 30
        return [0, 30, 60, 300].contains(value) ? UInt16(value) : 30
    }

    private struct Entry {
        let snapshot: ClosedPaneSnapshot
        let expires: ContinuousClock.Instant
        let ready: Task<Bool, Never>
        let localName: String?
        let parkedLocal: Bool
        var timer: Task<Void, Never>?
    }
    private var entries: [Entry] = []
    private var reopening = false
    var canReopen: Bool { !reopening && entries.contains { $0.expires > .now } }

    func park(_ snapshot: ClosedPaneSnapshot, teardown: PaneRuntimeTeardown) -> Bool {
        let seconds = Self.seconds()
        guard seconds > 0, let runtime = teardown.terminalSession else { return false }
        let ready: Task<Bool, Never>
        var localName = teardown.parkedLocalSessionName
        if let remote = runtime as? DroneTerminalSession, remote.canPark {
            ready = Task { await remote.close(undoableSeconds: seconds) }
        } else if let local = runtime as? LocalTerminalSession, snapshot.destination.kind == .local {
            localName = local.persistentSessionName
            ready = Task { true }
        } else { return false }
        if entries.count == 32 { discard(entries.removeFirst()) }
        var entry = Entry(snapshot: snapshot, expires: .now + .seconds(seconds), ready: ready,
                          localName: localName, parkedLocal: teardown.parkedLocalSessionName != nil)
        entry.timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.expire(pane: snapshot.pane)
        }
        entries.append(entry)
        return true
    }

    private func expire(pane: UUID) {
        if let i = entries.firstIndex(where: { $0.snapshot.pane == pane }) { discard(entries.remove(at: i)) }
    }

    private func discard(_ entry: Entry) {
        entry.timer?.cancel()
        if let name = entry.localName { Task { _ = await PersistentTerminalSession.closeSession(sessionName: name) } }
    }

    func discardAll() {
        entries.forEach(discard)
        entries.removeAll()
    }

    func reopen(in window: PilotWindowController) async {
        guard canReopen, let entry = entries.last else { return }
        reopening = true
        defer { reopening = false }
        let snapshot = entry.snapshot
        func workspaceInWindow() -> Workspace? {
            if window.surface == .main { return window.store.workspaces.first { $0.id == snapshot.workspace } }
            return window.extensionController.mountedWorkspaces.first { $0.workspace.id == snapshot.workspace }?.workspace
        }
        guard await entry.ready.value, let workspace = workspaceInWindow(),
              entry.expires > .now, !workspace.panes.contains(where: { $0.id == snapshot.pane }) else { expire(pane: snapshot.pane); return }
        var remote: (any DroneParkedTerminalClient)?
        if snapshot.destination.kind == .drone {
            guard let drone = snapshot.destination.droneID, let id = snapshot.destination.remoteSessionID,
                  let client = TerminalSessionProvider.shared.parkedClient(for: drone) else { return }
            do { try await client.undoClose(sessionID: id); remote = client } catch { return }
        }
        guard let index = entries.firstIndex(where: { $0.snapshot.pane == snapshot.pane }),
              workspaceInWindow() === workspace, workspace.restoreClosedTerminal(snapshot) else {
            if let remote, let id = snapshot.destination.remoteSessionID {
                let remaining = ContinuousClock.now.duration(to: entry.expires).components.seconds
                try? await remote.reparkAfterFailedRestore(sessionID: id, seconds: UInt16(clamping: max(1, remaining)))
            }
            return
        }
        entries.remove(at: index).timer?.cancel()
        TerminalFastCommandStore.setCommand(snapshot.fastCommand, for: snapshot.pane)
        TerminalRunTargetStore.setParkedLocalSession(entry.parkedLocal, paneID: snapshot.pane)
        _ = window.revealPane(withID: snapshot.pane)
    }
}

extension Workspace {
    @MainActor func restoreClosedTerminal(_ snapshot: ClosedPaneSnapshot) -> Bool {
        guard modelContext?.saveEarlierChangesBeforeDestructiveChange(operation: "Reopening closed terminal") ?? true else { return false }
        let id = snapshot.pane
        let existing: Pane?
        do { existing = try modelContext?.fetch(FetchDescriptor<Pane>(predicate: #Predicate { $0.id == id })).first } catch { return false }
        guard existing?.workspace == nil else { return false }
        let pane = existing ?? Pane(kind: .terminal, currentDirectory: snapshot.directory, terminalDestination: snapshot.destination)
        pane.id = id
        pane.sortOrder = snapshot.order
        pane.isCollapsed = false
        pane.terminalDestinationRaw = snapshot.destination.kind.rawValue
        pane.terminalDroneIDRaw = snapshot.destination.droneID?.uuidString
        pane.terminalRemoteSessionIDRaw = snapshot.destination.remoteSessionID?.uuidString
        pane.terminalDroneNameRaw = snapshot.destination.droneName
        if let placeholderID = snapshot.placeholder, panes.count == 1, panes[0].id == placeholderID, panes[0].isChoosingMode {
            panes.removeFirst()
        }
        panes.append(pane)
        selectedPaneID = id
        frontmostTerminalPaneID = id
        syncDefaultRootPathForPaneTransfer()
        return modelContext?.saveReporting(operation: "Reopening closed terminal", rollbackOnFailure: true) ?? true
    }
}
