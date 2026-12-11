import Foundation
import Testing
@testable import Pilot

@Suite("Simulator runtime names")
struct SimctlRuntimeNameTests {
    private static let prefix = "com.apple.CoreSimulator.SimRuntime."

    @Test
    func generalRuntimesKeepTheirShortName() {
        #expect(SimctlBridge.runtimeDisplayName(Self.prefix + "iOS-26-4") == "iOS 26.4")
        #expect(SimctlBridge.runtimeDisplayName(Self.prefix + "watchOS-11-0") == "watchOS 11.0")
    }

    @Test
    func deviceSpecificRuntimesShowTheirHardwareVariant() {
        #expect(SimctlBridge.runtimeDisplayName(Self.prefix + "iOS-27-2-iPhone19-4") == "iOS 27.2 (iPhone19,4)")
    }

    @Test
    func sortKeysOrderNumericallyAndKeepVariantsDistinct() {
        let older = SimctlBridge.runtimeSortKey(Self.prefix + "iOS-9-0")
        let general = SimctlBridge.runtimeSortKey(Self.prefix + "iOS-27-2")
        let variant = SimctlBridge.runtimeSortKey(Self.prefix + "iOS-27-2-iPhone19-4")
        #expect(older < general)
        #expect(general != variant)
        #expect(general < variant)
    }

    @Test
    func bootToleratesAlreadyBootedAndBootingStatesOnly() {
        #expect(SimctlBridge.isAlreadyBootedOrBootingMessage("Unable to boot device in current state: Booted"))
        #expect(SimctlBridge.isAlreadyBootedOrBootingMessage("Unable to boot device in current state: Booting"))
        #expect(SimctlBridge.isAlreadyBootedOrBootingMessage("Device is already booted"))
        #expect(!SimctlBridge.isAlreadyBootedOrBootingMessage("Invalid device: 0000"))
        #expect(!SimctlBridge.isAlreadyBootedOrBootingMessage("Unable to boot device in current state: Creating"))
    }
}

@Suite("Simulator stale-connection detection and recovery")
struct SimulatorConnectivityPolicyTests {
    private func healthySnapshot(
        isContextValid: Bool = true,
        invalidationReason: String? = nil,
        initialServiceGen: UInt64 = 1,
        currentServiceGen: UInt64 = 1,
        stateString: String = "Booted",
        initialBootGen: UInt64 = 3,
        currentBootGen: UInt64 = 3,
        ioBootGen: UInt64? = 3,
        ioServiceGen: UInt64? = 1
    ) -> SimConnectionHealthSnapshot {
        SimConnectionHealthSnapshot(
            isContextValid: isContextValid,
            invalidationReason: invalidationReason,
            initialServiceConnectionGeneration: initialServiceGen,
            currentServiceConnectionGeneration: currentServiceGen,
            stateString: stateString,
            initialBootGeneration: initialBootGen,
            currentBootGeneration: currentBootGen,
            ioBootGeneration: ioBootGen,
            ioServiceConnectionGeneration: ioServiceGen
        )
    }

    @Test("Healthy CoreSimulator snapshot passes validation")
    func healthySnapshotPasses() {
        #expect(healthySnapshot().invalidationReasonIfUnhealthy() == nil)
    }

    @Test("Invalidated SimServiceContext is never reused")
    func detectsInvalidatedContext() {
        let snapshot = healthySnapshot(isContextValid: false, invalidationReason: "XPC interrupted")
        #expect(snapshot.invalidationReasonIfUnhealthy() == .contextInvalidated("XPC interrupted"))
    }

    @Test("CoreSimulatorService generation change invalidates stale connection")
    func detectsServiceConnectionGenerationChange() {
        let snapshot = healthySnapshot(initialServiceGen: 1, currentServiceGen: 2)
        #expect(snapshot.invalidationReasonIfUnhealthy() == .serviceReconnected)
    }

    @Test("External shutdown and reboot transitions are classified accurately")
    func detectsShutdownAndReboot() {
        let shutdown = healthySnapshot(stateString: "Shutdown").invalidationReasonIfUnhealthy()
        #expect(shutdown == .deviceNotBooted("Shutdown"))
        #expect(shutdown?.isExternalShutdown == true)

        let shuttingDown = healthySnapshot(stateString: "Shutting Down").invalidationReasonIfUnhealthy()
        #expect(shuttingDown == .deviceNotBooted("Shutting Down"))
        #expect(shuttingDown?.isExternalShutdown == true)

        let booting = healthySnapshot(stateString: "Booting").invalidationReasonIfUnhealthy()
        #expect(booting == .deviceNotBooted("Booting"))
        #expect(booting?.isExternalShutdown == false)

        let rebooted = healthySnapshot(initialBootGen: 3, currentBootGen: 4, ioBootGen: 4)
            .invalidationReasonIfUnhealthy()
        #expect(rebooted == .deviceRebooted)
    }

    @Test("Stale SimDeviceIOClient generation mismatch is rejected before capture")
    func detectsStaleIOClientGenerations() {
        let staleBootIO = healthySnapshot(initialBootGen: 5, currentBootGen: 5, ioBootGen: 4)
        #expect(staleBootIO.invalidationReasonIfUnhealthy() == .staleIOClient)

        let staleServiceIO = healthySnapshot(initialServiceGen: 2, currentServiceGen: 2, ioServiceGen: 1)
        #expect(staleServiceIO.invalidationReasonIfUnhealthy() == .staleIOClient)
    }

    @Test("External shutdown does not trigger reconnect loop")
    func externalShutdownStopsCleanly() {
        var policy = SimulatorReconnectPolicy()
        let decision = policy.recordInvalidation(
            reason: .deviceNotBooted("Shutdown"),
            deviceName: "iPhone 17",
            now: 100,
            streamingSince: 99
        )
        #expect(decision == .externalShutdown("iPhone 17 was shut down."))
        #expect(policy.consecutiveQuickRecoveries == 0)
    }

    @Test("Stale connections auto-recover with bounded thrash protection")
    func reconnectPolicyBoundsRapidFailuresAndResetsAfterHealthyStream() {
        var policy = SimulatorReconnectPolicy(
            recoveryDelay: .milliseconds(250),
            thrashWindow: 15,
            maxQuickRecoveries: 2
        )

        // First rapid invalidation after boot reconnects and re-verifies boot.
        let first = policy.recordInvalidation(
            reason: .deviceRebooted,
            deviceName: "iPhone 17",
            now: 10,
            streamingSince: 5
        )
        #expect(first == .reconnect(delay: .milliseconds(250), reverifyBoot: true))
        #expect(policy.consecutiveQuickRecoveries == 1)

        // Surface loss does not need full boot re-verification.
        let second = policy.recordInvalidation(
            reason: .surfaceUnavailable,
            deviceName: "iPhone 17",
            now: 14,
            streamingSince: 11
        )
        #expect(second == .reconnect(delay: .milliseconds(250), reverifyBoot: false))
        #expect(policy.consecutiveQuickRecoveries == 2)

        // Third rapid failure exceeds cap and surfaces an actionable failure.
        let third = policy.recordInvalidation(
            reason: .contextInvalidated("daemon crashed"),
            deviceName: "iPhone 17",
            now: 18,
            streamingSince: 15
        )
        if case .giveUp(let message) = third {
            #expect(message.contains("iPhone 17"))
            #expect(message.contains("Retry"))
        } else {
            Issue.record("Expected giveUp after exceeding maxQuickRecoveries, got \(third)")
        }

        // After streaming healthily past thrashWindow, quick-recovery budget resets.
        let recoveredLater = policy.recordInvalidation(
            reason: .staleIOClient,
            deviceName: "iPhone 17",
            now: 200,
            streamingSince: 100
        )
        #expect(recoveredLater == .reconnect(delay: .milliseconds(250), reverifyBoot: false))
        #expect(policy.consecutiveQuickRecoveries == 0)
    }
}
