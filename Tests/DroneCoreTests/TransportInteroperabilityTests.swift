import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import DroneCore

final class TransportInteroperabilityTests: XCTestCase {
    func testPinnedHandshakeCarriesBothPayloads() throws {
        let pilot = Curve25519.KeyAgreement.PrivateKey()
        let worker = Curve25519.KeyAgreement.PrivateKey()
        let offer = try NoiseIK.Initiator.start(staticKey: pilot, responderStatic: worker.publicKey, payload: Data("pilot".utf8))
        let responder = try NoiseIK.Responder.receive(staticKey: worker, message: offer.message, expectedInitiator: pilot.publicKey)
        XCTAssertEqual(responder.initiatorPayload, Data("pilot".utf8))
        let response = try responder.respond(payload: Data("worker".utf8))
        let accepted = try offer.takeState().receive(response.message)
        XCTAssertEqual(accepted.payload, Data("worker".utf8))
        XCTAssertEqual(accepted.keys, response.keys)
    }
}
