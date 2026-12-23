import Foundation
import Observation

// DeviceCaptureRegistry — keyed by Pane.id so the SwiftUI toolbar in
// `ContentView` and the `DevicePaneView` it lives next to share the
// same `DeviceCaptureSession`. Mirrors the pattern used by the Ghostty
// terminal views which look themselves up by paneID.
// Observable so pane titles re-render when a session first appears.
@MainActor
@Observable
final class DeviceCaptureRegistry {
    static let shared = DeviceCaptureRegistry()

    private var sessions: [UUID: DeviceCaptureSession] = [:]
    private var wirelessSessions: [UUID: WirelessDeviceSession] = [:]

    func wirelessSession(for paneID: UUID) -> WirelessDeviceSession {
        if let session = wirelessSessions[paneID] { return session }
        let session = WirelessDeviceSession(paneID: paneID)
        wirelessSessions[paneID] = session
        return session
    }

    func existingWirelessSession(for paneID: UUID) -> WirelessDeviceSession? {
        wirelessSessions[paneID]
    }

    func session(for paneID: UUID) -> DeviceCaptureSession {
        if let existing = sessions[paneID] {
            return existing
        }
        let session = DeviceCaptureSession(paneID: paneID)
        sessions[paneID] = session
        return session
    }

    func existingSession(for paneID: UUID) -> DeviceCaptureSession? {
        sessions[paneID]
    }

    /// Pauses pane-bound rendering and audio while keeping the shared per-UDID
    /// USB capture stream warm across workspace switches (zero USB re-enumeration).
    func suspend(paneID: UUID) {
        sessions[paneID]?.suspendPresentation()
        wirelessSessions[paneID]?.stop()
    }

    /// Destructive pane deletion also removes its durable device preference.
    func remove(paneID: UUID) {
        clearPreference(paneID: paneID)
    }

    /// Clears the durable choice and evicts its stopped runtime session.
    /// Deletion transactions call this only after their SwiftData save succeeds.
    func clearPreference(paneID: UUID) {
        PhoneControl.shared.stop(for: paneID)
        sessions.removeValue(forKey: paneID)?.stop()
        wirelessSessions.removeValue(forKey: paneID)?.stop()
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: DeviceCaptureSession.preferenceKey(for: paneID))
        defaults.removeObject(forKey: DeviceCaptureSession.preferenceNameKey(for: paneID))
    }
}
