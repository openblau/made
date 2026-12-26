import Foundation

enum ProofFixtures {
    static let workspaceID = UUID(uuidString: "31831831-8318-4318-8318-318318318318")!
}

enum ProofError: Error {
    case invalidClientArguments
    case invalidOutputStream
    case unexpectedMessage
    case expectedDisconnect
    case expectedMalformedConnection
    case idempotencyProofFailed
    case pairingProofFailed
    case clientFailed(Int32)
}

@main
struct DroneProtocolProof {
    static func main() {
        do {
            try verifyCompressedOutput()
            try verifySnapshotAttach()
            switch CommandLine.arguments.dropFirst().first {
            case "server":
                var server = ProofServer()
                try server.run()
            case "client":
                try ProofClient(arguments: CommandLine.arguments).run()
            default:
                throw ProofError.invalidClientArguments
            }
        } catch {
            FileHandle.standardError.write(Data("drone protocol proof failed: \(error)\n".utf8))
            exit(1)
        }
    }
    private static func verifySnapshotAttach() throws {
        let request = UUID()
        let session = DroneSessionID(rawValue: UUID())
        let base = DroneTerminalCursor(sequence: 31, offset: 1023)
        let screen = DroneOutputBody(sequence: base.sequence, offset: base.offset, data: Data("visible".utf8), isFinal: false)
        let attached = DroneEnvelope(kind: .attached, requestID: request, sessionID: session,
                                     body: .attached(DroneAttachedBody(snapshotCursor: base, screen: screen)))
        try attached.validate()
        let decoded = try JSONDecoder().decode(DroneEnvelope.self, from: JSONEncoder().encode(attached))
        guard decoded == attached else { throw ProofError.unexpectedMessage }
        let legacy = DroneEnvelope(kind: .attached, requestID: request, sessionID: session)
        let legacyDecoded = try JSONDecoder().decode(DroneEnvelope.self, from: JSONEncoder().encode(legacy))
        guard legacyDecoded == legacy else { throw ProofError.unexpectedMessage }
        do {
            try DroneAttachedBody(snapshotCursor: .zero, screen: screen).validate()
            throw ProofError.unexpectedMessage
        } catch DroneProtocolError.malformedMessage {}
    }

    private static func verifyCompressedOutput() throws {
        let body = DroneOutputBody(sequence: 8, offset: 96_012, data: Data(String(repeating: "building target...\r\n", count: 2048).utf8), isFinal: false)
        let envelope = DroneEnvelope(kind: .output, sessionID: DroneSessionID(), body: .output(body))
        let encoded = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: true, compressTerminal: true)
        guard encoded[3] == 1, encoded.count * 10 <= body.data.count * 4,
              try DroneProtocolCodec.decodeNegotiated(encoded, allowBinary: true, compressTerminal: true) == envelope,
              (try? DroneProtocolCodec.decodeNegotiated(encoded, allowBinary: true)) == nil else { throw ProofError.invalidOutputStream }
        var oversized = encoded
        oversized.replaceSubrange(36..<40, with: [0xff, 0xff, 0xff, 0xff])
        var truncated = encoded
        truncated.removeLast()
        guard (try? DroneProtocolCodec.decodeNegotiated(oversized, allowBinary: true, compressTerminal: true)) == nil,
              (try? DroneProtocolCodec.decodeNegotiated(truncated, allowBinary: true, compressTerminal: true)) == nil,
              DroneTerminalCompression.encode(Data("echo".utf8)) == nil else { throw ProofError.invalidOutputStream }
    }

}
