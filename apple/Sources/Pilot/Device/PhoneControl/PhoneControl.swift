import CoreBluetooth
import Foundation
@preconcurrency import IOBluetooth
import Observation
import OSLog
@preconcurrency import PhoneHIDKit

private let phoneControlLog = Logger(subsystem: "app.blau.pilot", category: "PhoneControl")

/// Drives the iPhone shown in a wired Device pane from this Mac: Pilot
/// becomes a Bluetooth pointer + keyboard and AssistiveTouch turns the
/// pointer into touches. No Developer Mode and nothing installed on the
/// phone. See docs/iphone-control.md for the setup flow and threat model.
///
/// One live USB preview owns the Bluetooth service at a time. Selecting
/// another Device pane transfers ownership and invalidates pending input.
@MainActor
@Observable
final class PhoneControl {
    static let shared = PhoneControl()

    enum Status: Equatable {
        case off
        /// Reading the phone over USB, enabling AssistiveTouch, starting Bluetooth.
        case preparing(String)
        /// Published and waiting for the phone to open its HID channels.
        case waitingForPhone(phoneName: String, macName: String)
        case connected(phoneName: String)
        case failed(String)
    }

    private(set) var status: Status = .off
    /// The Device pane that owns control.
    private(set) var paneID: UUID?

    struct Target: Equatable {
        let paneID: UUID
        let captureID: String
        let address: String
        let connectionID: UUID
    }

    private(set) var target: Target?
    private var captureID: String?
    private var activeUDID: String?
    private var activeCaptureName: String?

    func target(for pane: UUID, capture: String?) -> Target? {
        guard let target, target.paneID == pane, target.captureID == capture else { return nil }
        return target
    }

    var isConnected: Bool { if case .connected = status { true } else { false } }

    @ObservationIgnored private let usb = USBPhoneBridge()
    @ObservationIgnored private var bridge: CBHIDBridge?
    @ObservationIgnored private var expectedAddress: String?
    @ObservationIgnored private var phoneName = "iPhone"
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var cachedMacName: String?
    @ObservationIgnored private var preparedByUDID: [String: (name: String, address: String)] = [:]
    @ObservationIgnored private var usbObserverToken: UUID?
    private var macName: String { cachedMacName ?? "this Mac" }

    private static let maxTransientUSBSetupRetries = 6

    // Serial input queue: AssistiveTouch needs small gaps between a hover,
    // a press and a release, so every report goes through one pump.
    @ObservationIgnored private var queue: [(target: Target, input: Input)] = []
    @ObservationIgnored private var pumping = false
    @ObservationIgnored private var pressed = false
    @ObservationIgnored private var keyboardPressed = false
    @ObservationIgnored private var lastPoint = PhonePoint(x: 0.5, y: 0.5)
    @ObservationIgnored private var generation = 0

    /// Pending events beyond this are dropped; a stalled channel must not
    /// grow memory without bound.
    static let maximumQueuedInputs = 256

    enum Input: Equatable {
        case text(PhoneText)
        case key(modifiers: UInt8, usage: UInt8)
        case keyUp
        case assistiveTouchMenu
        case gesture([PhoneGesturePath.Step])
    }

    // MARK: Lifecycle

    /// A visible USB stream starts control automatically. Repeated renders
    /// leave the current session alone. Only a new selection can take it
    /// away from a different live pane.
    func activate(
        paneID: UUID,
        captureID: String,
        udid: String? = nil,
        name: String?,
        selected: Bool,
        retry: Bool = false
    ) {
        if self.paneID == paneID, self.captureID == captureID {
            guard retry, case .failed = status else { return }
        } else if let owner = self.paneID, owner != paneID, !selected {
            return
        }
        if retry, let udid {
            preparedByUDID.removeValue(forKey: AppleDeviceIdentity.normalize(udid))
        }
        installUSBChangeObserverIfNeeded()
        disable()
        self.paneID = paneID
        self.captureID = captureID
        self.activeUDID = udid
        self.activeCaptureName = name
        let request = generation
        status = .preparing("Finding the iPhone over USB…")
        setupTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.prepare(request: request, captureID: captureID, udid: udid, captureName: name)
        }
    }

    private func installUSBChangeObserverIfNeeded() {
        guard usbObserverToken == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        usbObserverToken = AppleDeviceSupervisor.shared.addUSBChangeObserver { [weak self] in
            self?.handleUSBTopologyChanged()
        }
    }

    private func handleUSBTopologyChanged() {
        let connectedKeys = Set(AppleDeviceSupervisor.shared.devices.compactMap { $0.udid.map(AppleDeviceIdentity.normalize) })
        preparedByUDID = preparedByUDID.filter { connectedKeys.contains($0.key) }
        if case .failed = status, let paneID, let captureID {
            activate(paneID: paneID, captureID: captureID, udid: activeUDID, name: activeCaptureName, selected: true, retry: true)
        }
    }

    func stop(for paneID: UUID) {
        if self.paneID == paneID { disable() }
    }

    private func disable() {
        generation += 1
        cancelReconnect()
        retryCount = 0
        setupTask?.cancel()
        setupTask = nil
        queue.removeAll()
        let release: [UInt8]? = keyboardPressed ? PhoneHIDReport.keyboard(modifiers: 0, usage: 0)
            : pressed ? PhoneHIDReport.pointer(buttons: 0, at: lastPoint) : nil
        pressed = false
        keyboardPressed = false
        let existingBridge = bridge
        let existingAddress = expectedAddress
        bridge = nil
        expectedAddress = nil
        target = nil
        captureID = nil
        activeUDID = nil
        activeCaptureName = nil
        paneID = nil
        status = .off
        guard let existingBridge else { return }
        if let release, let existingAddress {
            existingBridge.sendReport(Data(release), toPeerWithAddress: existingAddress) { _ in
                existingBridge.disconnectPeer(withAddress: existingAddress)
                existingBridge.stop()
            }
        } else {
            if let existingAddress { existingBridge.disconnectPeer(withAddress: existingAddress) }
            Task.detached(priority: .utility) {
                existingBridge.stop()
            }
        }
    }

    private func resolveMacName() async -> String {
        if let cachedMacName { return cachedMacName }
        let resolved = await Task.detached(priority: .utility) {
            Host.current().localizedName ?? "this Mac"
        }.value
        cachedMacName = resolved
        return resolved
    }

    private func prepare(request: Int, captureID: String?, udid: String?, captureName: String?) async {
        do {
            try Self.checkBluetoothPermission()
            async let resolvedMacNameTask = resolveMacName()

            // Reuse verified AssistiveTouch + Bluetooth address when the same
            // physical phone stayed connected across a workspace switch.
            if let udid,
               let cached = preparedByUDID[AppleDeviceIdentity.normalize(udid)] {
                phoneName = cached.name
                let resolvedMacName = await resolvedMacNameTask
                guard request == generation else { return }
                let formatted = Self.formatted(cached.address)
                let isPaired = await Task.detached(priority: .userInitiated) {
                    IOBluetoothDevice(addressString: formatted)?.isPaired() == true
                }.value
                guard request == generation else { return }
                try startBluetooth(expecting: cached.address, serviceName: resolvedMacName)
                if isPaired { reconnect(cached.address) } else { waitForPairing() }
                return
            }

            // Wait for any in-flight USB Config 5 -> 6 transition to settle before
            // opening `AMDeviceStartSession` so usbmuxd does not return 0xe8000013.
            let settleKey = udid ?? captureID ?? ""
            let settleDelay = AppleDeviceSupervisor.shared.usbSettleRemaining(forDeviceKey: settleKey)
            if settleDelay > 0 {
                try await Task.sleep(for: .milliseconds(Int((settleDelay * 1000).rounded())))
                guard request == generation else { return }
            }

            var retryDelay: TimeInterval = 0.5
            var preparedAddress: String?
            var preparedUDID: String?

            for attempt in 0...Self.maxTransientUSBSetupRetries {
                guard request == generation else { return }
                do {
                    let (resolvedUDID, address) = try await runUSBSetupOnce(
                        request: request,
                        captureID: captureID,
                        udid: udid,
                        captureName: captureName
                    )
                    preparedUDID = resolvedUDID
                    preparedAddress = address
                    break
                } catch is CancellationError {
                    return
                } catch {
                    guard request == generation else { return }
                    guard attempt < Self.maxTransientUSBSetupRetries, Self.isTransientUSBError(error) else {
                        throw error
                    }
                    retryDelay = AppleDeviceCircuitBreaker.decorrelatedJitter(
                        previous: retryDelay,
                        base: 0.5,
                        cap: 4.0,
                        randomUnit: Double.random(in: 0...1)
                    )
                    phoneControlLog.notice("transient USB setup error (attempt \(attempt + 1)): \(error.localizedDescription, privacy: .public); retrying in \(String(format: "%.2f", retryDelay))s")
                    status = .preparing("Waiting for \(phoneName) over USB…")
                    try await Task.sleep(for: .milliseconds(Int((retryDelay * 1000).rounded())))
                }
            }

            guard request == generation, let address = preparedAddress else { return }
            if let preparedUDID {
                preparedByUDID[AppleDeviceIdentity.normalize(preparedUDID)] = (phoneName, address)
            }
            let resolvedMacName = await resolvedMacNameTask
            guard request == generation else { return }
            let formatted = Self.formatted(address)
            let isPaired = await Task.detached(priority: .userInitiated) {
                IOBluetoothDevice(addressString: formatted)?.isPaired() == true
            }.value
            guard request == generation else { return }
            try startBluetooth(expecting: address, serviceName: resolvedMacName)
            if isPaired { reconnect(address) } else { waitForPairing() }
        } catch is CancellationError {
        } catch {
            guard request == generation else { return }
            phoneControlLog.error("setup failed: \(error.localizedDescription, privacy: .public)")
            fail(error.localizedDescription)
        }
    }

    private func runUSBSetupOnce(
        request: Int,
        captureID: String?,
        udid: String?,
        captureName: String?
    ) async throws -> (udid: String, address: String) {
        let targetUDID: String
        var needsTrust = false
        if let udid, !udid.isEmpty {
            targetUDID = udid
            if let captureName, !captureName.isEmpty { phoneName = captureName }
            if let known = AppleDeviceSupervisor.shared.devices.first(where: {
                $0.udid.map(AppleDeviceIdentity.normalize) == AppleDeviceIdentity.normalize(udid)
            }) {
                needsTrust = known.readiness == .needsTrust
            }
        } else {
            let phones = try await usbPhones()
            guard request == generation else { throw CancellationError() }
            guard let phone = Self.match(phones, captureID: captureID, captureName: captureName) else {
                throw PhoneControlError(phones.isEmpty
                    ? "No iPhone is connected over USB. Connect it with a cable to set up control."
                    : "Couldn't tell which USB iPhone this pane is showing. Disconnect the others and try again.")
            }
            phoneName = phone.name
            targetUDID = phone.udid
            needsTrust = !phone.trusted
        }

        if needsTrust {
            status = .preparing("Unlock \(phoneName) and tap Trust…")
            let trusted = try await usbCall { self.usb.requestTrust(forIdentifier: targetUDID, completion: $0) }
            guard request == generation else { throw CancellationError() }
            if !trusted.name.isEmpty { phoneName = trusted.name }
        }
        status = .preparing("Turning on AssistiveTouch…")
        let prepared: USBPhone
        do {
            prepared = try await usbCall { self.usb.preparePhone(withIdentifier: targetUDID, completion: $0) }
        } catch let error as NSError where error.domain == "PhoneHIDKit.USBPhone" && (error.code == 4 || error.code == 5) {
            guard request == generation else { throw CancellationError() }
            status = .preparing("Unlock \(phoneName) and tap Trust…")
            _ = try await usbCall { self.usb.requestTrust(forIdentifier: targetUDID, completion: $0) }
            guard request == generation else { throw CancellationError() }
            status = .preparing("Turning on AssistiveTouch…")
            prepared = try await usbCall { self.usb.preparePhone(withIdentifier: targetUDID, completion: $0) }
        }
        guard request == generation else { throw CancellationError() }
        if !prepared.name.isEmpty { phoneName = prepared.name }
        guard let address = Self.normalizedAddress(prepared.bluetoothAddress) else {
            throw PhoneControlError("\(phoneName) didn't report a Bluetooth address. Keep it unlocked and try again.")
        }
        return (targetUDID, address)
    }

    nonisolated static func isTransientUSBError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "PhoneHIDKit.USBPhone" {
            // Transient USB / lockdownd errors during Config 5 <-> 6 re-enumeration
            // or while waiting for the device to unlock (not unavailable/permission errors).
            return [2, 3, 4, 5, 6, 9].contains(nsError.code)
        }
        return false
    }

    private func fail(_ message: String) {
        let owner = paneID
        let device = captureID
        let udid = activeUDID
        let name = activeCaptureName
        disable()
        paneID = owner
        captureID = device
        activeUDID = udid
        activeCaptureName = name
        status = .failed(message)
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func waitForPairing() {
        cancelReconnect()
        status = .waitingForPhone(phoneName: phoneName, macName: macName)
        // CoreBluetooth can request access after setup has already started.
        reconnectTask = Task { [weak self] in
            while CBManager.authorization == .notDetermined {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            do { try Self.checkBluetoothPermission() } catch { self?.fail(error.localizedDescription) }
        }
    }

    /// One outstanding request per phone. Failed attempts back off like ShortReel.
    private func reconnect(_ address: String) {
        cancelReconnect()
        status = .preparing("Connecting to \(phoneName) over Bluetooth…")
        bridge?.requestConnection(address: address)
        reconnectTask = Task { [weak self] in
            for _ in 0..<45 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled else { return }
                do { try Self.checkBluetoothPermission() } catch { self?.fail(error.localizedDescription); return }
            }
            guard let self, !Task.isCancelled, !isConnected, expectedAddress == address else { return }
            bridge?.cancelConnectionRequest(address: address)
            scheduleReconnect(address)
        }
    }

    private func scheduleReconnect(_ address: String) {
        cancelReconnect()
        let delay = min(1 << retryCount, 30)
        retryCount = min(retryCount + 1, 5)
        status = .preparing("Reconnecting to \(phoneName)… Keep it unlocked.")
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, !isConnected, expectedAddress == address else { return }
            reconnect(address)
        }
    }

    private func startBluetooth(expecting address: String, serviceName: String) throws {
        let bridge = CBHIDBridge()
        // Callbacks arrive on the bridge's queue; @Sendable keeps them out
        // of main-actor isolation, and each hops to the main actor.
        let epoch = generation
        bridge.onLog = { @Sendable message in phoneControlLog.debug("\(message, privacy: .public)") }
        bridge.onPeerChannelsChanged = { @Sendable [weak self] state in
            let address = state.address, ready = state.hasControlChannel && state.hasInterruptChannel
            Task { @MainActor in
                guard self?.generation == epoch else { return }
                self?.channelsChanged(address: address, ready: ready)
            }
        }
        bridge.onPeerDisconnected = { @Sendable [weak self] address in
            Task { @MainActor in
                guard self?.generation == epoch else { return }
                self?.peerDisconnected(address: address)
            }
        }
        bridge.onConnectionFailed = { @Sendable [weak self] address, error in
            let message = error.localizedDescription
            Task { @MainActor in
                guard self?.generation == epoch else { return }
                self?.connectionFailed(address: address, message: message)
            }
        }
        try bridge.start(withServiceName: serviceName, serviceRecord: PhoneHIDServiceRecord.makeRecord(serviceName: serviceName))
        self.bridge = bridge
        expectedAddress = address
    }

    private func channelsChanged(address: String, ready: Bool) {
        guard let expectedAddress, bridge != nil else { return }
        guard address == expectedAddress else {
            // Only the phone identified over USB may drive the session.
            phoneControlLog.notice("rejected HID peer \(address, privacy: .private)")
            bridge?.disconnectPeer(withAddress: address)
            return
        }
        if ready {
            cancelReconnect()
            retryCount = 0
            if target == nil, let paneID, let captureID {
                target = Target(paneID: paneID, captureID: captureID, address: address, connectionID: UUID())
            }
            status = .connected(phoneName: phoneName)
        } else if isConnected {
            peerDisconnected(address: address)
        }
    }

    private func peerDisconnected(address: String) {
        guard address == expectedAddress, isConnected else { return }
        target = nil
        queue.removeAll()
        pressed = false
        keyboardPressed = false
        scheduleReconnect(address)
    }

    private func connectionFailed(address: String, message: String) {
        guard address == expectedAddress, !isConnected else { return }
        // The phone can still connect from its AssistiveTouch device list.
        phoneControlLog.notice("reconnect failed: \(message, privacy: .public)")
        scheduleReconnect(address)
    }

    // MARK: Input

    @discardableResult
    func send(_ input: Input, to destination: Target?) -> Bool {
        guard let destination, target == destination, isConnected,
              queue.count < Self.maximumQueuedInputs else { return false }
        queue.append((destination, input))
        pump()
        return true
    }

    private func pump() {
        guard !pumping else { return }
        pumping = true
        let request = generation
        Task { [weak self] in
            while let self, request == self.generation, !self.queue.isEmpty {
                let input = self.queue.removeFirst()
                do {
                    try await self.perform(input.input, to: input.target)
                } catch {
                    guard self.target == input.target else { continue }
                    phoneControlLog.error("input failed: \(error.localizedDescription, privacy: .public)")
                    self.bridge?.disconnectPeer(withAddress: input.target.address)
                    self.peerDisconnected(address: input.target.address)
                }
            }
            self?.pumping = false
            if let self, !self.queue.isEmpty { self.pump() }
        }
    }

    private func perform(_ input: Input, to destination: Target) async throws {
        switch input {
        case .text(let text):
            for key in text.keys {
                try await keyReport(to: destination, modifiers: key.modifiers, usage: key.usage)
                try await Task.sleep(for: .milliseconds(18))
                try await keyReport(to: destination, modifiers: 0, usage: 0)
                try await Task.sleep(for: .milliseconds(18))
            }
        case .key(let modifiers, let usage):
            try await keyReport(to: destination, modifiers: modifiers, usage: usage)
        case .keyUp:
            try await keyReport(to: destination, modifiers: 0, usage: 0)
        case .assistiveTouchMenu:
            try await report(to: destination, buttons: 0, point: lastPoint)
            try await report(to: destination, buttons: PhoneHIDReport.secondaryButton, point: lastPoint)
            try await Task.sleep(for: .milliseconds(60))
            try await report(to: destination, buttons: 0, point: lastPoint)
        case .gesture(let steps):
            var stepError: (any Error)?
            do {
                for step in steps {
                    if step.delay > 0 { try await Task.sleep(for: .seconds(step.delay)) }
                    try await report(to: destination, buttons: step.pressed ? PhoneHIDReport.primaryButton : 0, point: step.point)
                    pressed = step.pressed
                }
            } catch {
                stepError = error
            }
            if target == destination, pressed {
                try? await report(to: destination, buttons: 0, point: lastPoint)
                pressed = false
            }
            if let stepError { throw stepError }
        }
    }

    private func keyReport(to destination: Target, modifiers: UInt8, usage: UInt8) async throws {
        try await send(to: destination, PhoneHIDReport.keyboard(modifiers: modifiers, usage: usage))
        keyboardPressed = usage != 0
    }

    private func report(to destination: Target, buttons: UInt32, point: PhonePoint) async throws {
        let point = point.clamped
        try await send(to: destination, PhoneHIDReport.pointer(buttons: buttons, at: point))
        lastPoint = point
    }

    private func send(to destination: Target, _ bytes: [UInt8]) async throws {
        guard let bridge, target == destination else { throw PhoneControlError("Control is off.") }
        let payload = Data(bytes)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            bridge.sendReport(payload, toPeerWithAddress: destination.address) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        guard target == destination else { throw CancellationError() }
    }

    // MARK: USB

    /// A Sendable copy of what setup needs from a USBPhoneSnapshot.
    struct USBPhone: Equatable, Sendable {
        var udid: String
        var name: String
        var trusted: Bool
        var bluetoothAddress: String?

        init(udid: String, name: String, trusted: Bool, bluetoothAddress: String?) {
            self.udid = udid
            self.name = name
            self.trusted = trusted
            self.bluetoothAddress = bluetoothAddress
        }

        init(_ snapshot: USBPhoneSnapshot) {
            self.init(udid: snapshot.identifier, name: snapshot.name, trusted: snapshot.trusted,
                      bluetoothAddress: snapshot.bluetoothAddress)
        }
    }

    private func usbPhones() async throws -> [USBPhone] {
        try await withCheckedThrowingContinuation { continuation in
            usb.fetchConnectedPhones { @Sendable phones, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: phones.map(USBPhone.init)) }
            }
        }
    }

    private func usbCall(
        _ call: (@escaping @Sendable (USBPhoneSnapshot?, Error?) -> Void) -> Void
    ) async throws -> USBPhone {
        try await withCheckedThrowingContinuation { continuation in
            call { @Sendable phone, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let phone {
                    continuation.resume(returning: USBPhone(phone))
                } else {
                    continuation.resume(throwing: PhoneControlError("The iPhone disconnected from USB."))
                }
            }
        }
    }

    /// A device identifier takes precedence over a display name. An opaque
    /// capture identifier can use a unique USB name, but never an arbitrary peer.
    nonisolated static func match(_ phones: [USBPhone], captureID: String?, captureName: String?) -> USBPhone? {
        func key(_ value: String) -> String { value.lowercased().replacingOccurrences(of: "-", with: "") }
        if let captureID {
            let id = key(captureID)
            if let phone = phones.first(where: { key($0.udid) == id }) { return phone }
            if [24, 40].contains(id.count), id.allSatisfy(\.isHexDigit) { return nil }
        }
        guard let captureName else { return nil }
        let named = phones.filter { $0.name == captureName }
        return named.count == 1 ? named[0] : nil
    }

    /// 12 lowercase hex digits, or nil for anything that isn't a Bluetooth address.
    nonisolated static func normalizedAddress(_ raw: String?) -> String? {
        guard let raw, raw.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == ":" || $0 == "-") }) else { return nil }
        let digits = raw.lowercased().filter(\.isHexDigit)
        return digits.count == 12 ? digits : nil
    }

    nonisolated static func formatted(_ address: String) -> String {
        stride(from: 0, to: min(address.count, 12), by: 2)
            .map { address.dropFirst($0).prefix(2).uppercased() }
            .joined(separator: ":")
    }

    private static func checkBluetoothPermission() throws {
        switch CBManager.authorization {
        case .notDetermined, .allowedAlways: return
        case .denied: throw PhoneControlError("Bluetooth access is off for Pilot. Allow it in System Settings › Privacy & Security › Bluetooth, then try again.")
        case .restricted: throw PhoneControlError("Bluetooth is restricted on this Mac.")
        @unknown default: throw PhoneControlError("macOS couldn't confirm Bluetooth access for Pilot.")
        }
    }
}

struct PhoneControlError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
