#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Public cross-platform cryptographic facade exported by `DroneCore` so
/// portable targets (`Droned`, `DroneWorker`, and interoperability tests) use
/// the exact `NoiseIK`, `PacketCodec`, and `ReplayWindow` implementation shared
/// with macOS Pilot without duplicating cryptographic primitives.
public enum DroneCoreCrypto {
    public static let keyLength = NoiseIK.keyLength

    public struct SessionKeys: Equatable, @unchecked Sendable {
        public let initiatorToResponderKey: SymmetricKey
        public let initiatorToResponderBaseNonce: Data
        public let responderToInitiatorKey: SymmetricKey
        public let responderToInitiatorBaseNonce: Data

        fileprivate init(_ keys: TransportKeys) {
            initiatorToResponderKey = keys.initiatorToResponderKey
            initiatorToResponderBaseNonce = keys.initiatorToResponderBaseNonce.withBytes(counter: 0) { Data($0) }
            responderToInitiatorKey = keys.responderToInitiatorKey
            responderToInitiatorBaseNonce = keys.responderToInitiatorBaseNonce.withBytes(counter: 0) { Data($0) }
        }
    }

    public enum Error: Swift.Error, Equatable, Sendable {
        case invalidKey
        case unauthorizedPeer
        case malformedHandshake
        case invalidRecord
        case replayRejected
        case alreadyConsumed
    }

    public final class PendingInitiator: @unchecked Sendable {
        private let lock = NSLock()
        private var state: NoiseIK.Initiator?

        fileprivate init(state: consuming NoiseIK.Initiator) {
            self.state = consume state
        }

        public func receive(_ responseMessage: Data) throws -> (keys: SessionKeys, payload: Data) {
            lock.lock()
            let pending = state.take()
            lock.unlock()
            guard let pending = consume pending else { throw Error.alreadyConsumed }
            do {
                let result = try pending.receive(responseMessage)
                return (SessionKeys(result.keys), result.payload)
            } catch {
                throw Error.malformedHandshake
            }
        }
    }

    public final class PendingResponder: @unchecked Sendable {
        public let initiatorStaticPublicKey: Data
        public let initiatorPayload: Data
        private let lock = NSLock()
        private var state: NoiseIK.Responder?

        fileprivate init(state: consuming NoiseIK.Responder) {
            initiatorStaticPublicKey = state.initiatorStatic.rawRepresentation
            initiatorPayload = state.initiatorPayload
            self.state = consume state
        }

        public func respond(payload: Data = Data()) throws -> (keys: SessionKeys, message: Data) {
            lock.lock()
            let pending = state.take()
            lock.unlock()
            guard let pending = consume pending else { throw Error.alreadyConsumed }
            do {
                let result = try pending.respond(payload: payload)
                return (SessionKeys(result.keys), result.message)
            } catch {
                throw Error.malformedHandshake
            }
        }
    }

    public static func startInitiator(
        staticPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        responderStaticPublicKey: Curve25519.KeyAgreement.PublicKey,
        payload: Data
    ) throws -> (pending: PendingInitiator, message: Data) {
        do {
            let started = try NoiseIK.Initiator.start(
                staticKey: staticPrivateKey,
                responderStatic: responderStaticPublicKey,
                payload: payload
            )
            let message = started.message
            return (PendingInitiator(state: started.takeState()), message)
        } catch {
            throw Error.malformedHandshake
        }
    }

    public static func receiveResponder(
        staticPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        message: Data,
        allowedInitiators: [Curve25519.KeyAgreement.PublicKey]
    ) throws -> PendingResponder {
        guard !allowedInitiators.isEmpty else { throw Error.unauthorizedPeer }
        do {
            let responder = try NoiseIK.Responder.receive(
                staticKey: staticPrivateKey,
                message: message,
                allowedInitiators: allowedInitiators
            )
            return PendingResponder(state: responder)
        } catch NoiseIK.HandshakeError.unauthorizedPeer {
            throw Error.unauthorizedPeer
        } catch {
            throw Error.malformedHandshake
        }
    }

    /// Stateful AEAD record codec + replay window matching `DroneSecureChannel`
    /// byte-for-byte (`PacketCodec` version 1, `reliableControl` type 1, 4096-entry
    /// sliding replay window).
    public struct RecordCipher: @unchecked Sendable {
        private let sendKey: SymmetricKey
        private let sendNonce: BaseNonce
        private let receiveKey: SymmetricKey
        private let receiveNonce: BaseNonce
        private var outboundCounter: UInt64 = 0
        private var replay = ReplayWindow(size: 4_096)

        public init(
            sendKey: SymmetricKey,
            sendBaseNonce: Data,
            receiveKey: SymmetricKey,
            receiveBaseNonce: Data
        ) throws {
            guard sendBaseNonce.count == 12,
                  receiveBaseNonce.count == 12
            else { throw Error.invalidKey }
            self.sendKey = sendKey
            sendNonce = sendBaseNonce.withUnsafeBytes { BaseNonce($0) }
            self.receiveKey = receiveKey
            receiveNonce = receiveBaseNonce.withUnsafeBytes { BaseNonce($0) }
        }

        public mutating func seal(_ plaintext: Data, maxFrameBytes: Int = 1_048_576) throws -> Data {
            guard outboundCounter != UInt64.max else { throw Error.invalidRecord }
            do {
                let packet = try PacketCodec.seal(
                    type: .reliableControl,
                    counter: outboundCounter,
                    plaintext: plaintext,
                    key: sendKey,
                    baseNonce: sendNonce
                )
                guard packet.count <= maxFrameBytes else { throw Error.invalidRecord }
                outboundCounter += 1
                return packet
            } catch {
                throw Error.invalidRecord
            }
        }

        public mutating func open(_ packet: Data, maxFrameBytes: Int = 1_048_576) throws -> Data {
            guard packet.count <= maxFrameBytes else { throw Error.invalidRecord }
            do {
                let header = try PacketCodec.parseHeader(packet)
                guard header.type == .reliableControl, replay.canAccept(header.counter) else {
                    throw Error.replayRejected
                }
                let plaintext = try PacketCodec.openParsed(
                    packet,
                    counter: header.counter,
                    key: receiveKey,
                    baseNonce: receiveNonce
                )
                guard replay.accept(header.counter) else { throw Error.replayRejected }
                return plaintext
            } catch let error as Error {
                throw error
            } catch {
                throw Error.invalidRecord
            }
        }
    }
}
