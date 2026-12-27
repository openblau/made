import CryptoKit
import Darwin
import Foundation
import Testing

@Suite("Drone File Transfer Engine & transfer.v1")
struct DroneFileTransferTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-file-transfer-\(UUID().uuidString)", isDirectory: true)
        try DroneFileSystem.ensurePrivateDirectory(dir)
        return dir
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func filenameSanitizationStripsBiDiZeroWidthAndControlCharacters() throws {
        // RLO (U+202E), LRI/PDI (U+2066/U+2069), ZWSP (U+200B), BOM (U+FEFF), ASCII controls & CR/LF/NUL.
        let hostile = "report\u{202E}fdp.exe\u{200B}\u{2066}\u{2069}\u{FEFF}\u{0000}\r\n\u{001B}.png"
        let clean = try DroneFileTransferEngine.filename(hostile)
        #expect(clean == "reportfdp.exe.png")
        #expect(!clean.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x200B || $0.value < 0x20 })

        for rejected in ["", ".", "..", "a/b", "a\\b", ".drone-upload-abc", "\u{202E}\u{200B}\n", String(repeating: "a", count: 221)] {
            #expect(throws: DroneTerminalError.malformedInput) {
                _ = try DroneFileTransferEngine.filename(rejected)
            }
        }
    }

    @Test func terminalUploadAutoNumbersCollisionsAndRespectsStash() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = DroneFileTransferEngine(quota: 1_048_576, freeFloor: 0)
        let owner = DroneFileTransferEngine.Owner(pairing: UUID(), session: UUID())
        let payload = Data("hello-upload".utf8)
        let digest = Self.sha256Hex(payload)

        func upload(name: String, stash: Bool) async throws -> URL {
            let id = try await engine.begin(owner: owner, root: root, directory: root, stash: stash, name: name, bytes: Int64(payload.count))
            _ = try await engine.append(payload, offset: 0, id: id, owner: owner)
            let path = try await engine.finish(id: id, owner: owner, sha256: digest)
            return URL(fileURLWithPath: path)
        }

        let first = try await upload(name: "Screenshot.png", stash: false)
        let second = try await upload(name: "Screenshot.png", stash: false)
        let third = try await upload(name: "Screenshot.png", stash: false)
        #expect(first.lastPathComponent == "Screenshot.png")
        #expect(second.lastPathComponent == "Screenshot (1).png")
        #expect(third.lastPathComponent == "Screenshot (2).png")

        let stashed = try await upload(name: "busy.png", stash: true)
        #expect(stashed.deletingLastPathComponent().lastPathComponent == ".drone-uploads")
        #expect(try Data(contentsOf: stashed) == payload)
    }

    @Test func fifoQuotaAndFreeDiskFloorAreEnforced() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("journal", isDirectory: true)
        let owner = DroneFileTransferEngine.Owner(pairing: UUID(), session: UUID())
        let bytes = Data(repeating: 0x5A, count: 16)
        let digest = Self.sha256Hex(bytes)

        // Free-disk floor rejects uploads when free space cannot satisfy floor + needed.
        let floorEngine = DroneFileTransferEngine(quota: 1024, freeFloor: UInt64.max)
        await #expect(throws: DroneTerminalError.resourceLimit) {
            _ = try await floorEngine.begin(owner: owner, root: root, directory: root, stash: true, name: "a.bin", bytes: 16)
        }

        // FIFO evicts oldest stashed files across restarts while keeping non-stashed files charged.
        let engine1 = DroneFileTransferEngine(journalDirectory: journal, quota: 32, freeFloor: 0)
        let id1 = try await engine1.begin(owner: owner, root: root, directory: root, stash: true, name: "one.bin", bytes: 16)
        _ = try await engine1.append(bytes, offset: 0, id: id1, owner: owner)
        let firstPath = try await engine1.finish(id: id1, owner: owner, sha256: digest)

        let id2 = try await engine1.begin(owner: owner, root: root, directory: root, stash: true, name: "two.bin", bytes: 16)
        _ = try await engine1.append(bytes, offset: 0, id: id2, owner: owner)
        let secondPath = try await engine1.finish(id: id2, owner: owner, sha256: digest)

        // Restart engine from journal and upload a third file; FIFO must evict one.bin.
        let engine2 = DroneFileTransferEngine(journalDirectory: journal, quota: 32, freeFloor: 0)
        let id3 = try await engine2.begin(owner: owner, root: root, directory: root, stash: false, name: "three.bin", bytes: 16)
        _ = try await engine2.append(bytes, offset: 0, id: id3, owner: owner)
        let thirdPath = try await engine2.finish(id: id3, owner: owner, sha256: digest)

        #expect(!FileManager.default.fileExists(atPath: firstPath))
        #expect(FileManager.default.fileExists(atPath: secondPath))
        #expect(FileManager.default.fileExists(atPath: thirdPath))
    }

    @Test func workspacePathCopyEnforcesAtomicStagingConflictsSymlinksAndRecovery() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: outside) }
        let journal = root.appendingPathComponent(".journal", isDirectory: true)
        let engine = DroneFileTransferEngine(journalDirectory: journal, quota: 4 * 1024 * 1024, freeFloor: 0)
        let owner = DroneFileTransferEngine.Owner(pairing: UUID(), session: DroneWorkspaceIDs.default)

        // Create nested directory and upload .env dotfile (non-Git folder!).
        let dirResult = try await engine.beginPath(owner: owner, root: root, relativePath: "non-git/config", bytes: 0, makeDirectory: true)
        #expect(dirResult.createdPath != nil)

        let envBytes = Data("API_TOKEN=local-only\n".utf8)
        let openEnv = try await engine.beginPath(owner: owner, root: root, relativePath: "non-git/config/.env", bytes: Int64(envBytes.count), makeDirectory: false)
        _ = try await engine.append(envBytes, offset: 0, id: openEnv.id, owner: owner)
        let envPath = try await engine.finish(id: openEnv.id, owner: owner, sha256: Self.sha256Hex(envBytes))
        #expect(try Data(contentsOf: URL(fileURLWithPath: envPath)) == envBytes)

        // Inspect & read back.
        let inspectedDir = try await engine.inspectPath(root: root, relativePath: "non-git/config")
        #expect(inspectedDir.exists && inspectedDir.isDirectory && inspectedDir.entries == [".env"])
        let readBack = try await engine.readPath(root: root, relativePath: "non-git/config/.env", offset: 0, maxBytes: 1024)
        #expect(readBack.data == envBytes && readBack.eof)

        // Pre-flight conflict checks: file over existing directory and directory over existing file fail cleanly.
        await #expect(throws: DroneTerminalError.invalidState) {
            _ = try await engine.beginPath(owner: owner, root: root, relativePath: "non-git/config", bytes: 4, makeDirectory: false)
        }
        await #expect(throws: DroneTerminalError.invalidState) {
            _ = try await engine.beginPath(owner: owner, root: root, relativePath: "non-git/config/.env", bytes: 0, makeDirectory: true)
        }

        // Cancelled replacement leaves original .env completely intact and removes staging file.
        let cancelled = try await engine.beginPath(owner: owner, root: root, relativePath: "non-git/config/.env", bytes: 5, makeDirectory: false)
        _ = try await engine.append(Data("part".utf8), offset: 0, id: cancelled.id, owner: owner)
        try await engine.cancel(id: cancelled.id, owner: owner)
        #expect(try Data(contentsOf: URL(fileURLWithPath: envPath)) == envBytes)
        let leftover = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("non-git/config").path)
        #expect(leftover == [".env"])

        // Symlink escapes and traversal attempts are refused.
        let linkURL = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: outside)
        await #expect(throws: DroneTerminalError.unauthorized) {
            _ = try await engine.beginPath(owner: owner, root: root, relativePath: "escape/pwn.txt", bytes: 4, makeDirectory: false)
        }
        await #expect(throws: DroneTerminalError.unauthorized) {
            _ = try await engine.inspectPath(root: root, relativePath: "escape")
        }
        await #expect(throws: DroneTerminalError.unauthorized) {
            _ = try await engine.beginPath(owner: owner, root: root, relativePath: "../outside.txt", bytes: 4, makeDirectory: false)
        }
    }

    @Test func transferV1BinaryCompressionHandlesBothTerminalAndWorkspaceFrames() throws {
        let payload = Data(repeating: 0x42, count: 64 * 1024)
        for session in [Optional(DroneSessionID()), nil] {
            let envelope = DroneEnvelope(
                kind: .transferChunk,
                requestID: UUID(),
                sessionID: session,
                body: .transfer(.chunk(id: UUID(), offset: 128, data: payload))
            )
            let wire = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: true)
            #expect(wire.count < payload.count / 4)
            let decoded = try DroneProtocolCodec.decodeNegotiated(wire, allowBinary: true)
            #expect(decoded == envelope)
        }
    }

    @Test func copySpecParsesPushPullFlagsAndRejectsAmbiguousArgs() throws {
        let push = try DroneCopySpec.parse(["-r", "--progress", "./assets", "mini:assets"], currentDirectory: "/work")
        #expect(push.direction == .push && push.drone == "mini" && push.localPath == "/work/assets" && push.remotePath == "assets" && push.recursive && push.progress)

        let pull = try DroneCopySpec.parse(["--drone", "smart", ":.env", "./.env.bak"], currentDirectory: "/work")
        #expect(pull.direction == .pull && pull.drone == "smart" && pull.remotePath == ".env" && pull.localPath == "/work/.env.bak" && !pull.recursive)

        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try DroneCopySpec.parse(["./a", "./b"], currentDirectory: "/work")
        }
        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try DroneCopySpec.parse(["mini:a", "mini:b"], currentDirectory: "/work")
        }
    }
}
