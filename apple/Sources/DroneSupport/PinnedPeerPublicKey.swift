import CryptoKit
import Foundation

/// Existing pins identify the static X25519 peer even when an additional
/// ephemeral algorithm is negotiated for each connection.
enum PinnedPeerPublicKey {
    static func x25519(_ text: String) -> Curve25519.KeyAgreement.PublicKey? {
        let tag = "v2:x25519:"
        let payload = text.hasPrefix(tag) ? text.dropFirst(tag.count) : text[...]
        guard payload.utf8.count == 44,
              let data = Data(base64Encoded: String(payload)), data.count == 32,
              data.base64EncodedString() == payload else { return nil }
        return try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
    }
}
