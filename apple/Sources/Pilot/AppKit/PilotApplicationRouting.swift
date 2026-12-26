import AppKit

@MainActor
extension PilotApp {
    func remoteInputSurface() -> WorkspacePaneSurface {
        // A sheet or Settings can be key while its parent workspace window is
        // still AppKit's main window, so consult both while Pilot is active.
        // Once the phone takes focus, rely on activation events remembered by
        // `PilotWindowController`; AppKit may no longer expose a key window.
        var activeWindows = [NSApp.keyWindow].compactMap { $0 }
        if NSApp.isActive, let mainWindow = NSApp.mainWindow {
            activeWindows.append(mainWindow)
        }
        for window in activeWindows {
            let windowID = CGWindowID(window.windowNumber)
            if let surface = PilotRemoteInputRoutingPolicy.surface(
                activeWindowID: windowID,
                mainWindowID: mainWindowID,
                extensionWindowID: extensionWindowID
            ) {
                lastRemoteInputSurface = surface
                return surface
            }
        }
        return lastRemoteInputSurface
    }

    func activeTerminalPane(
        in workspaceID: UUID?,
        on surface: WorkspacePaneSurface
    ) -> Pane? {
        guard let workspaceID,
              let mainWorkspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            return nil
        }

        var extensionWorkspace: Workspace?
        if surface == .extension {
            if extensionWorkspaceController.selectedSourceID != workspaceID
                || extensionWorkspaceController.workspace(forSourceID: workspaceID) == nil {
                // Keep Extendo's companion selection in lockstep before capturing
                // the target. Deferred presentation could otherwise update one
                // run-loop later and speech could land in the previous project.
                extensionWorkspaceController.synchronize(with: mainWorkspace)
            }
            extensionWorkspace = extensionWorkspaceController.workspace(forSourceID: workspaceID)
        }

        return PilotRemoteInputRoutingPolicy.terminalPane(
            on: surface,
            mainWorkspace: mainWorkspace,
            extensionWorkspace: extensionWorkspace
        )
    }

    func terminalView(for paneID: UUID?) -> GhosttyMetalView? {
        guard let paneID else { return nil }
        return GhosttyMetalView.view(for: paneID)
    }

    func activeTerminalView() -> GhosttyMetalView? {
        let surface = remoteInputSurface()
        return terminalView(for: activeTerminalPane(
            in: store.selectedWorkspaceID,
            on: surface
        )?.id)
    }

    func activeDictationPane(
        in workspaceID: UUID?,
        on surface: WorkspacePaneSurface
    ) -> Pane? {
        guard let workspaceID,
              let mainWorkspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            return nil
        }

        var extensionWorkspace: Workspace?
        if surface == .extension {
            if extensionWorkspaceController.selectedSourceID != workspaceID
                || extensionWorkspaceController.workspace(forSourceID: workspaceID) == nil {
                extensionWorkspaceController.synchronize(with: mainWorkspace)
            }
            extensionWorkspace = extensionWorkspaceController.workspace(forSourceID: workspaceID)
        }

        return PilotRemoteInputRoutingPolicy.dictationPane(
            on: surface,
            mainWorkspace: mainWorkspace,
            extensionWorkspace: extensionWorkspace
        )
    }

    var walkieDelivery: PilotWalkieDelivery {
        PilotWalkieDelivery(store: store, terminalPaneID: { [self] workspaceID in
            guard let pane = activeDictationPane(in: workspaceID, on: remoteInputSurface()),
                  pane.kind == .terminal else { return nil }
            return pane.id
        }, agentChatPaneID: { [self] workspaceID in
            guard let pane = activeDictationPane(in: workspaceID, on: remoteInputSurface()),
                  pane.kind == .agentChat else { return nil }
            return pane.id
        }, terminalSession: { [self] paneID in
            for workspace in store.workspaces {
                let companion = extensionWorkspaceController.workspace(forSourceID: workspace.id)
                if let pane = workspace.panes.first(where: { $0.id == paneID })
                    ?? companion?.panes.first(where: { $0.id == paneID }) {
                    return TerminalSessionProvider.shared.existingSession(for: pane)
                }
            }
            return nil
        })
    }

    func selectRemoteWorkspace(_ workspaceID: UUID, on surface: WorkspacePaneSurface) {
        if workspaceID == WorkspaceStore.remoteDesktopWorkspaceID {
            store.enterRemoteDesktopMode()
            return
        }
        store.selectWorkspace(workspaceID)
        guard let dictationPane = activeDictationPane(in: workspaceID, on: surface) else { return }
        dictationPane.workspace?.selectedPaneID = dictationPane.id
        guard dictationPane.kind == .terminal else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            // Rapid volume taps can select another workspace before the native controller
            // attaches its view. An older delayed focus must not undo them.
            guard store.selectedWorkspaceID == workspaceID,
                  dictationPane.workspace?.selectedPaneID == dictationPane.id,
                  remoteInputSurface() == surface else { return }
            _ = GhosttyMetalView.focus(paneID: dictationPane.id)
        }
    }

    var selectedTerminalView: GhosttyMetalView? {
        guard let pane = keyWindowController?.selectedPane,
              pane.kind == .terminal else { return nil }
        return terminalView(for: pane.id)
    }

    func copyOrCaptureScreenshot() {
        // If a text editor (sheet field, address bar, etc.) is the
        // first responder, let it handle the standard copy.
        if let responder = NSApp.keyWindow?.firstResponder,
           responder is NSText {
            sendStandardEditAction(#selector(NSText.copy(_:)))
            return
        }

        // In a device, Simulator, or Android pane: ⌘C grabs a screenshot to
        // the clipboard, and each session's `clipboardCopyCount` drives its
        // toast. The menu command owns ⌘C, so the panes never see the key.
        if let pane = keyWindowController?.selectedPane {
            switch pane.kind {
            case .device:
                DeviceCaptureRegistry.shared.session(for: pane.id).copyScreenshotToClipboard()
                return
            case .simulator:
                SimulatorRegistry.shared.session(for: pane.id).copyScreenshotToClipboard()
                return
            case .android:
                AndroidDeviceRegistry.shared.session(for: pane.id).copyScreenshotToClipboard()
                return
            case .terminal, .browser, .editor, .agentChat:
                break
            }
        }

        sendStandardEditAction(#selector(NSText.copy(_:)))
    }

    func pasteIntoSelectedPane() {
        // If a text editor (sheet field, alert, address bar, etc.) is the
        // first responder, let it handle paste normally — otherwise the
        // terminal beneath the sheet would steal the keystroke.
        if let responder = NSApp.keyWindow?.firstResponder,
           responder is NSText {
            sendStandardEditAction(#selector(NSText.paste(_:)))
            return
        }

        // In an Android pane: ⌘V types the clipboard on the device. Must be
        // handled here — the menu command owns the key equivalent, so the
        // pane's host view never sees the keystroke.
        if let pane = keyWindowController?.selectedPane,
           pane.kind == .android {
            AndroidDeviceRegistry.shared.session(for: pane.id)
                .pasteFromClipboard()
            return
        }

        if let terminal = selectedTerminalView {
            terminal.paste(nil)
            return
        }

        sendStandardEditAction(#selector(NSText.paste(_:)))
    }

    func sendStandardEditAction(_ selector: Selector) {
        NSApp.sendAction(selector, to: nil, from: nil)
    }

    func handleCompanionDroneAction(_ action: CompanionDroneAction) {
        switch action {
        case .pauseDrone(let id), .resumeDrone(let id):
            guard let record = droneStore.records.first(where: { $0.id == id }) else { return }
            if case .pauseDrone = action, !record.isPaused { try? droneStore.pause(id: id) }
            if case .resumeDrone = action, record.isPaused { try? droneStore.resume(id: id) }
        case .markDroneHarvestSeen(let droneID, let jobID):
            guard let artifact = droneStore.availableHarvests.values.first(where: {
                UUID(uuidString: $0.jobId) == jobID && droneStore.harvestOrigins[$0.jobId] == droneID
            }) else { return }
            droneStore.dismissHarvest(artifact, from: droneID)
        }
    }

    func sharePairingPrompt(_ request: DronePairingRequest) {
        let host = droneStore.records.first { $0.id == request.peerID.rawValue }?.name ?? "Drone"
        let octets = request.verificationCode.split(separator: ":", omittingEmptySubsequences: false)
        guard octets.count == 8, octets.allSatisfy({ $0.utf8.count == 2 && $0.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) } }),
              let prompt = CompanionInteractivePrompt(id: request.id, kind: .dronePairing, title: request.isKeyChange ? "Verify changed Drone identity" : "Verify Drone pairing",
                  detail: "Compare " + request.verificationCode + " on the Drone before approving.", droneName: DashboardBound.string(host, max: 80),
                  options: ["Approve matching code", "Reject"], expiresAt: Date().addingTimeInterval(180).timeIntervalSince1970) else { return }
        CompanionPromptCoordinator.shared.present(prompt) { [weak self] index in
            guard let self, self.companionsEnabled, droneStore.pairingRequests[request.id] == request else { return false }
            droneStore.resolvePairing(requestID: request.id, approved: index == 0)
            return true
        }
    }

    func setupSync() {
        guard !didSetupSync else {
            syncService.start()
            return
        }
        didSetupSync = true

        secureIdentity.send = { [weak self] in self?.syncService.send($0) }
        syncService.onReceive = { [weak self] (message: SyncMessage) in
            guard let self else { return }
            switch message {
            case .mouseMove(let m):
                // 125 Hz trackpad events never affect status chrome; skip presentation refreshes.
                MouseBridge.shared.move(dx: m.dx, dy: m.dy)
                return
            case .mouseClick:
                MouseBridge.shared.click()
                return
            case .selectWorkspace(let sel):
                // Workspace selection follows the active Pilot window.
                selectRemoteWorkspace(sel.workspaceID, on: remoteInputSurface())
            case .selectTab(let sel):
                if sel.workspaceID == WorkspaceStore.remoteDesktopWorkspaceID {
                    _ = store.selectRemoteDesktopTab(sel.tabID)
                    publishWalkieDetailIfNeeded(force: true)
                    return
                }
                // Focus the workspace and tab selected on Walkie.
                store.selectWorkspace(sel.workspaceID)
                if let workspace = store.workspaces.first(where: { $0.id == sel.workspaceID }),
                   workspace.panes.contains(where: { $0.id == sel.tabID }) {
                    workspace.selectedPaneID = sel.tabID
                    // Ghostty focus is a no-op for browser/device panes.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        guard let self else { return }
                        guard store.selectedWorkspaceID == sel.workspaceID,
                              workspace.selectedPaneID == sel.tabID else { return }
                        _ = GhosttyMetalView.focus(paneID: sel.tabID)
                    }
                }
                publishWalkieDetailIfNeeded(force: true)
            case .observeWorkspace(let request):
                observedWalkieWorkspaceID = request.workspaceID
                lastWalkieDetailSnapshot = nil
                publishWalkieDetailIfNeeded(force: true)
                return
            case .droneAction(let action):
                if companionsEnabled { handleCompanionDroneAction(action) }
                return
            case .interactivePromptReply(let id, let option):
                guard companionsEnabled else { return }
                _ = CompanionPromptCoordinator.shared.respond(id: id, option: option)
                return
            case .interactivePrompt, .interactivePromptDismissed, .workspaceState, .workspaceDetail, .buildRunUpdate:
                return
            case .deviceStatus(let status):
                peerDeviceStatus = status
            case .voiceRecord(let command):
                switch command.control {
                case .start:
                    walkieDeliveryQueue.start(command)
                case .stop:
                    walkieDeliveryQueue.stop(command)
                }
            case .transcribedSpeech(let speech):
                walkieDeliveryQueue.receive(speech)
            case .executeTranscript(let command):
                walkieDeliveryQueue.execute(command)
            case .followBuild(let request):
                buildPush.follow(request, available: actionWatcher.recentRuns)
                return
            case .unfollowBuild(let request):
                buildPush.stop(runKey: request.runKey)
                return
            case .terminalInput(.enter):
                walkieDeliveryQueue.enterSelection()
            case .deviceKey(let announce):
                // Auto-exchange device keys with Walkie (issue #51).
                secureIdentity.receive(announce)
            }
            self.refreshPresentations()
        }
        syncService.start()

        // Re-broadcast workspace state only when it actually changed; the 1s
        // tick otherwise encoded + sent an identical payload to Walkie every
        // second for the whole session. Reset on disconnect so a reconnecting
        // peer always gets a fresh snapshot.
        @MainActor final class LastBroadcast {
            var summaries: [WorkspaceSummary]?
            var selectedID: UUID?
            var runs: [BuildWorkflowRun]?
            var dashboard: DashboardSnapshotEnvelope?
        }
        let lastBroadcast = LastBroadcast()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard syncService.isConnected else {
                    lastBroadcast.summaries = nil
                    lastBroadcast.selectedID = nil
                    lastBroadcast.runs = nil
                    lastBroadcast.dashboard = nil
                    observedWalkieWorkspaceID = nil
                    lastWalkieDetailSnapshot = nil
                    return
                }
                let summaries = store.syncSummaries
                let selectedID = store.selectedSyncWorkspaceID
                let runs = actionWatcher.recentRuns
                let dashboard = dashboardPublisher.envelope
                if summaries != lastBroadcast.summaries
                    || selectedID != lastBroadcast.selectedID
                    || runs != lastBroadcast.runs
                    || dashboard != lastBroadcast.dashboard {
                    lastBroadcast.summaries = summaries
                    lastBroadcast.selectedID = selectedID
                    lastBroadcast.runs = runs
                    lastBroadcast.dashboard = dashboard
                    let state = WorkspaceState(
                        workspaces: summaries,
                        selectedWorkspaceID: selectedID,
                        workflowRuns: runs,
                        actionsDashboard: dashboard.actions,
                        usageDashboard: dashboard.usage,
                        runnersDashboard: dashboard.runners,
                        dronesDashboard: dashboard.drones
                    )
                    syncService.send(.workspaceState(state))
                }
                publishWalkieDetailIfNeeded(force: false)
            }
        }
    }

    func publishWalkieDetailIfNeeded(force: Bool) {
        guard syncService.isConnected,
              let workspaceID = observedWalkieWorkspaceID,
              let snapshot = store.walkieDetailSnapshot(for: workspaceID) else { return }
        guard force || snapshot != lastWalkieDetailSnapshot else { return }
        lastWalkieDetailSnapshot = snapshot
        syncService.send(.workspaceDetail(snapshot))
    }

    func openDashboard(_ url: URL) {
        guard DashboardDeepLink.open(url, store: store) else { return }
        showMain()
        mainWindow?.refresh()
        NSApp.activate(ignoringOtherApps: true)
    }

    func sendLocalDeviceStatus() {
        let status = DeviceStatus(audioOutput: headphoneDetector.audioOutput)
        syncService.send(.deviceStatus(status))
    }
}
