import CryptoKit
import Foundation
#if os(macOS)
import Darwin
#endif

// MARK: - Errors

/// Errors raised during Pilot-side git bundle sync planning, compression,
/// header/integrity verification, and chunked transfer framing.
enum DroneGitBundleSyncError: Error, Equatable, Sendable {
    case invalidWorkspaceId
    case invalidSHA
    case invalidBaseRef
    case invalidRepository(String)
    case invalidBundleHeader
    case corruptBundle
    case tipMismatch(expected: String, actual: String)
    case missingHeadRef
    case bundleTooLarge(actualBytes: Int, limitBytes: Int)
    case compressionFailed(String)
    case decompressionFailed(String)
    case zstdUnavailable
    case gitUnavailable
    case gitCommandFailed(command: String, exitCode: Int32, stderr: String)
    case processTimedOut(command: String)
    case chunkValidationFailed(String)
    case chunkTransferMismatch
    case chunkOutOfOrder(expected: Int, received: Int)
    case chunkTotalBytesMismatch(expected: Int, actual: Int)
    case checksumMismatch(expected: String, actual: String)
    case transferLimitExceeded
    case unsupportedPlatform

    /// Maps sync errors onto canonical wire error codes from `DroneWireErrorCode`.
    var wireErrorCode: String? {
        switch self {
        case .tipMismatch: DroneWireErrorCode.tipMismatch
        case .invalidBundleHeader, .corruptBundle, .missingHeadRef,
             .decompressionFailed, .checksumMismatch, .chunkTotalBytesMismatch:
            DroneWireErrorCode.bundleApplyFailed
        case .bundleTooLarge, .transferLimitExceeded: DroneWireErrorCode.resourceLimit
        default: nil
        }
    }
}

// MARK: - Cross-Platform Validation & Hashing

/// Strict validators and git-ref helpers shared across macOS and iOS targets.
/// All peer- and workspace-supplied identifiers are validated before touching
/// git refs, filesystem paths, or subprocess argument lists.
enum DroneGitBundleSyncValidation {
    static let syncRefPrefix = "refs/sync/"
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// Validates a workspace identifier for safe use in `refs/sync/<workspace_id>`:
    /// 1...128 ASCII bytes, starts with alphanumeric (forbids leading `-`, `.`, `/`),
    /// contains only `[A-Za-z0-9._-]`, contains no `..`, and does not end in `.` or `.lock`.
    static func validateWorkspaceId(_ workspaceId: String) throws {
        guard isValidWorkspaceId(workspaceId) else { throw DroneGitBundleSyncError.invalidWorkspaceId }
    }

    static func isValidWorkspaceId(_ workspaceId: String) -> Bool {
        let bytes = Array(workspaceId.utf8)
        guard (1 ... DroneLimits.maxWorkspaceIdBytes).contains(bytes.count),
              let first = bytes.first, isASCIIAlphaNum(first),
              !workspaceId.contains(".."), !workspaceId.hasSuffix("."), !workspaceId.hasSuffix(".lock")
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 45 || $0 == 95 || $0 == 46 }
    }

    /// Strict git object SHA validation: 40 (SHA-1) or 64 (SHA-256) lowercase hex chars.
    static func validateSHA(_ sha: String) throws {
        guard isValidSHA(sha) else { throw DroneGitBundleSyncError.invalidSHA }
    }

    static func isValidSHA(_ sha: String) -> Bool {
        let bytes = Array(sha.utf8)
        return (bytes.count == 40 || bytes.count == 64) && bytes.allSatisfy(isLowercaseHexDigit)
    }

    /// Validates a lowercase 64-character SHA-256 hex digest.
    static func validateSHA256(_ digest: String) throws {
        let bytes = Array(digest.utf8)
        guard bytes.count == 64, bytes.allSatisfy(isLowercaseHexDigit) else {
            throw DroneGitBundleSyncError.invalidSHA
        }
    }

    /// Validates an optional `baseRef` using `DroneToolValidation.validate(baseRef:)`.
    static func validateBaseRef(_ baseRef: String?) throws {
        guard let baseRef else { return }
        do { try DroneToolValidation.validate(baseRef: baseRef) } catch {
            throw DroneGitBundleSyncError.invalidBaseRef
        }
    }

    /// Returns the Pilot-side tracking ref `refs/sync/<workspace_id>`.
    static func syncRefName(for workspaceId: String) throws -> String {
        try validateWorkspaceId(workspaceId)
        return syncRefPrefix + workspaceId
    }

    /// Computes lowercase hex SHA-256 digest of `data`.
    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in digest {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }

    static func isLowercaseHexDigit(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
    }
}

// MARK: - Compression Policy (§6)

/// Pilot-side wire compression policy (§6): `.local` links use uncompressed bundles;
/// `.tailnet` and `.remote` links always use `.zstd` regardless of drone advertisement.
enum DroneBundleCompressionPolicy {
    static func compression(
        for linkClass: DroneLinkClass,
        droneAdvertised _: DroneBundleCompression = .none
    ) -> DroneBundleCompression {
        switch linkClass {
        case .local: .none
        case .tailnet, .remote: .zstd
        }
    }

    /// Derives bundle compression from a benchmark measurement, defaulting to `.zstd`
    /// when missing or expired.
    static func compression(
        for benchmark: DroneThroughputBenchmarkResult?,
        now: Date = Date(),
        droneAdvertised: DroneBundleCompression = .none
    ) -> DroneBundleCompression {
        guard let benchmark, !benchmark.isExpired(now: now) else { return .zstd }
        return compression(for: benchmark.linkClass, droneAdvertised: droneAdvertised)
    }
}

// MARK: - Bundle & Zstd Header Verification

/// Parsed header of a Git v2 or v3 bundle file, including PACK header metadata.
struct DroneGitBundleHeader: Equatable, Sendable {
    enum ObjectFormat: String, Equatable, Sendable {
        case sha1
        case sha256

        var hexLength: Int { self == .sha1 ? 40 : 64 }
        var digestByteCount: Int { self == .sha1 ? 20 : 32 }
    }

    struct Reference: Equatable, Sendable {
        let sha: String
        let name: String
    }

    static let v2Signature = Data("# v2 git bundle\n".utf8)
    static let v3Signature = Data("# v3 git bundle\n".utf8)
    static let packMagic: [UInt8] = [0x50, 0x41, 0x43, 0x4B] // "PACK"
    static let zstdMagic: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD] // 0xFD2FB528 LE
    static let minimumZstdFrameBytes = 9
    static let maxHeaderBytes = 1_048_576
    static let maxHeaderLines = 4_096

    let version: Int
    let objectFormat: ObjectFormat
    let prerequisites: [String]
    let references: [Reference]
    let packOffset: Int
    let packVersion: UInt32
    let packObjectCount: UInt32

    /// The advertised `HEAD` commit SHA from the bundle header, if present.
    var headTip: String? { references.first(where: { $0.name == "HEAD" })?.sha }

    /// Validates the Git v2/v3 bundle header, ref/prerequisite entries, and PACK header.
    static func verifyBundleHeader(_ data: Data, maxBytes: Int = DroneLimits.maxToolSyncTotalBytes) throws -> DroneGitBundleHeader {
        guard maxBytes >= 1, data.count <= maxBytes else {
            throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: data.count, limitBytes: maxBytes)
        }
        guard !data.isEmpty else { throw DroneGitBundleSyncError.invalidBundleHeader }

        let base = data.startIndex
        let version: Int
        let cursor: Int
        if startsWith(data, prefix: v2Signature) {
            (version, cursor) = (2, base + v2Signature.count)
        } else if startsWith(data, prefix: v3Signature) {
            (version, cursor) = (3, base + v3Signature.count)
        } else {
            throw DroneGitBundleSyncError.invalidBundleHeader
        }

        let parsed = try parseHeaderLines(data, version: version, start: cursor)
        guard data.endIndex - parsed.packStart >= 12 + parsed.objectFormat.digestByteCount else {
            throw DroneGitBundleSyncError.invalidBundleHeader
        }
        for index in 0 ..< 4 where data[parsed.packStart + index] != packMagic[index] {
            throw DroneGitBundleSyncError.invalidBundleHeader
        }
        let packVersion = readBE32(data, at: parsed.packStart + 4)
        guard packVersion == 2 || packVersion == 3 else { throw DroneGitBundleSyncError.invalidBundleHeader }
        return DroneGitBundleHeader(
            version: version, objectFormat: parsed.objectFormat,
            prerequisites: parsed.prerequisites, references: parsed.references,
            packOffset: parsed.packStart - base, packVersion: packVersion,
            packObjectCount: readBE32(data, at: parsed.packStart + 8)
        )
    }

    /// Validates both the bundle header AND the packfile's trailing SHA-1 / SHA-256 checksum.
    static func verifyBundleIntegrity(_ data: Data, maxBytes: Int = DroneLimits.maxToolSyncTotalBytes) throws -> DroneGitBundleHeader {
        let header = try verifyBundleHeader(data, maxBytes: maxBytes)
        let packStart = data.startIndex + header.packOffset
        let trailerStart = data.endIndex - header.objectFormat.digestByteCount
        let payload = data[packStart ..< trailerStart]
        let computed: Data = switch header.objectFormat {
        case .sha1: Data(Insecure.SHA1.hash(data: payload))
        case .sha256: Data(SHA256.hash(data: payload))
        }
        guard computed == data[trailerStart ..< data.endIndex] else { throw DroneGitBundleSyncError.corruptBundle }
        return header
    }

    /// Validates the Zstandard frame magic (`0xFD2FB528` LE) and bounded frame size.
    static func verifyZstdHeader(_ data: Data, maxBytes: Int = DroneLimits.maxToolSyncTotalBytes) throws {
        guard maxBytes >= 1, data.count <= maxBytes else {
            throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: data.count, limitBytes: maxBytes)
        }
        guard data.count >= minimumZstdFrameBytes else { throw DroneGitBundleSyncError.invalidBundleHeader }
        for index in 0 ..< 4 where data[data.startIndex + index] != zstdMagic[index] {
            throw DroneGitBundleSyncError.invalidBundleHeader
        }
    }

    /// Validates wire bundle bytes according to their declared `compression`.
    static func verifyWireBundleHeader(
        _ data: Data,
        compression: DroneBundleCompression,
        maxBytes: Int = DroneLimits.maxToolSyncTotalBytes
    ) throws {
        switch compression {
        case .none: _ = try verifyBundleHeader(data, maxBytes: maxBytes)
        case .zstd: try verifyZstdHeader(data, maxBytes: maxBytes)
        case .lzfse:
            guard (8...max(8, maxBytes)).contains(data.count), data.count <= maxBytes,
                  ["bvx-", "bvx1", "bvx2", "bvxn"].contains(String(decoding: data.prefix(4), as: UTF8.self)) else {
                throw DroneGitBundleSyncError.invalidBundleHeader
            }
        }
    }

    private struct ParsedHeaderLines {
        let objectFormat: ObjectFormat
        let prerequisites: [String]
        let references: [Reference]
        let packStart: Int
    }

    private static func parseHeaderLines(_ data: Data, version: Int, start: Int) throws -> ParsedHeaderLines {
        let headerLimit = min(data.endIndex, data.startIndex + maxHeaderBytes)
        var cursor = start
        var objectFormat: ObjectFormat = .sha1
        var prerequisites: [String] = []
        var references: [Reference] = []
        var lineCount = 0

        while cursor < headerLimit {
            guard let newline = data[cursor ..< headerLimit].firstIndex(of: 0x0A) else {
                throw DroneGitBundleSyncError.invalidBundleHeader
            }
            if newline == cursor {
                guard !references.isEmpty else { throw DroneGitBundleSyncError.invalidBundleHeader }
                return ParsedHeaderLines(
                    objectFormat: objectFormat, prerequisites: prerequisites,
                    references: references, packStart: newline + 1
                )
            }
            lineCount += 1
            guard lineCount <= maxHeaderLines else { throw DroneGitBundleSyncError.invalidBundleHeader }
            let slice = data[cursor ..< newline]
            guard !slice.contains(0), !slice.contains(0x0D),
                  let line = String(data: slice, encoding: .utf8)
            else { throw DroneGitBundleSyncError.invalidBundleHeader }

            if line.hasPrefix("@") {
                objectFormat = try parseCapabilityLine(line, version: version, current: objectFormat)
            } else if line.hasPrefix("-") {
                prerequisites.append(try parsePrerequisiteLine(line, hexLength: objectFormat.hexLength))
            } else {
                references.append(try parseReferenceLine(line, hexLength: objectFormat.hexLength))
            }
            cursor = newline + 1
        }
        throw DroneGitBundleSyncError.invalidBundleHeader
    }

    private static func parseCapabilityLine(
        _ line: String,
        version: Int,
        current: ObjectFormat
    ) throws -> ObjectFormat {
        guard version >= 3 else { throw DroneGitBundleSyncError.invalidBundleHeader }
        let capability = String(line.dropFirst())
        guard !capability.isEmpty, capability.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            throw DroneGitBundleSyncError.invalidBundleHeader
        }
        if capability.hasPrefix("object-format=") {
            switch capability.dropFirst("object-format=".count) {
            case "sha1": return .sha1
            case "sha256": return .sha256
            default: throw DroneGitBundleSyncError.invalidBundleHeader
            }
        }
        return current
    }

    private static func parsePrerequisiteLine(_ line: String, hexLength: Int) throws -> String {
        let remainder = line.dropFirst()
        let token = remainder.firstIndex(of: " ").map { remainder[..<$0] } ?? remainder
        let sha = String(token)
        guard sha.utf8.count == hexLength,
              sha.utf8.allSatisfy(DroneGitBundleSyncValidation.isLowercaseHexDigit)
        else { throw DroneGitBundleSyncError.invalidBundleHeader }
        return sha
    }

    private static func parseReferenceLine(_ line: String, hexLength: Int) throws -> Reference {
        guard let space = line.firstIndex(of: " ") else { throw DroneGitBundleSyncError.invalidBundleHeader }
        let sha = String(line[..<space])
        let refName = String(line[line.index(after: space)...])
        guard sha.utf8.count == hexLength,
              sha.utf8.allSatisfy(DroneGitBundleSyncValidation.isLowercaseHexDigit),
              !refName.isEmpty, refName.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
        else { throw DroneGitBundleSyncError.invalidBundleHeader }
        return Reference(sha: sha, name: refName)
    }

    private static func startsWith(_ data: Data, prefix: Data) -> Bool {
        data.count >= prefix.count && data[data.startIndex ..< (data.startIndex + prefix.count)] == prefix
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }
}

// MARK: - Sync Plan & Prepared Bundle Models

/// A wire-ready git bundle prepared for `toolSync` transmission or chunking.
struct DronePreparedGitBundle: Equatable, Sendable {
    let workspaceId: String
    let tip: String
    let baseRef: String?
    let compression: DroneBundleCompression
    let rawBundleByteCount: Int
    let wireBundleData: Data
    let wireBundleSHA256: String
    let objectCount: Int

    var isDelta: Bool { baseRef != nil }

    func makeSyncRequest(transferId: UUID? = nil) -> DroneToolSyncRequest {
        DroneToolSyncRequest(
            workspaceId: workspaceId, bundle: wireBundleData, tip: tip, baseRef: baseRef,
            compression: compression, transferId: transferId, chunkIndex: 0, totalChunks: 1,
            totalBytes: wireBundleData.count, bundleSHA256: wireBundleSHA256
        )
    }

    func makeChunkedSyncRequests(
        maxChunkBytes: Int = DroneLimits.maxSyncChunkBytes,
        transferId: UUID? = nil
    ) throws -> [DroneToolSyncRequest] {
        try DroneSyncChunker.split(
            makeSyncRequest(transferId: transferId),
            maxChunkBytes: maxChunkBytes,
            transferId: transferId
        )
    }
}

/// Output of Pilot-side bundle sync planning: either already synced at `HEAD` or a new bundle.
enum DroneGitBundleSyncPlan: Equatable, Sendable {
    case upToDate(workspaceId: String, tip: String, baseRef: String)
    case sync(DronePreparedGitBundle)

    var workspaceId: String {
        switch self {
        case .upToDate(let workspaceId, _, _): workspaceId
        case .sync(let bundle): bundle.workspaceId
        }
    }

    var tip: String {
        switch self {
        case .upToDate(_, let tip, _): tip
        case .sync(let bundle): bundle.tip
        }
    }

    var isUpToDate: Bool {
        if case .upToDate = self { return true }
        return false
    }

    var preparedBundle: DronePreparedGitBundle? {
        if case .sync(let bundle) = self { return bundle }
        return nil
    }
}

// MARK: - Chunking & Reassembly Codec (`DroneSyncChunker`)

/// Result of feeding one `DroneToolSyncRequest` chunk into `DroneSyncChunker.Reassembler`.
enum DroneSyncReassemblyStep: Equatable, Sendable {
    case needsMoreChunks(DroneToolSyncChunkAck)
    case completed(DroneSyncReassembledTransfer)
}

/// Completed wire bundle transfer produced by `DroneSyncChunker` reassembly.
struct DroneSyncReassembledTransfer: Equatable, Sendable {
    let workspaceId: String
    let tip: String
    let baseRef: String?
    let compression: DroneBundleCompression
    let bundleData: Data
    let bundleSHA256: String
    let transferId: UUID?
    let chunkCount: Int

    func asSyncRequest() -> DroneToolSyncRequest {
        DroneToolSyncRequest(
            workspaceId: workspaceId, bundle: bundleData, tip: tip, baseRef: baseRef,
            compression: compression, transferId: transferId, chunkIndex: 0, totalChunks: 1,
            totalBytes: bundleData.count, bundleSHA256: bundleSHA256
        )
    }
}

/// Cross-platform chunking and bounded streaming reassembly codec for `toolSync`
/// transfers exceeding single Noise frame limits (`DroneLimits.maxFrameBytes`).
struct DroneSyncChunker: Sendable {
    let maxChunkBytes: Int
    let maxTotalBytes: Int

    init(
        maxChunkBytes: Int = DroneLimits.maxSyncChunkBytes,
        maxTotalBytes: Int = DroneLimits.maxToolSyncTotalBytes
    ) {
        self.maxChunkBytes = maxChunkBytes
        self.maxTotalBytes = maxTotalBytes
    }

    func split(_ request: DroneToolSyncRequest, transferId: UUID? = nil) throws -> [DroneToolSyncRequest] {
        try Self.split(request, maxChunkBytes: maxChunkBytes, maxTotalBytes: maxTotalBytes, transferId: transferId)
    }

    /// Splits a logical `DroneToolSyncRequest` into validated wire chunks bounded by
    /// `maxChunkBytes` (`<= DroneLimits.maxSyncChunkBytes`), populating `totalBytes`
    /// and `bundleSHA256`.
    static func split(
        _ request: DroneToolSyncRequest,
        maxChunkBytes: Int = DroneLimits.maxSyncChunkBytes,
        maxTotalBytes: Int = DroneLimits.maxToolSyncTotalBytes,
        transferId: UUID? = nil
    ) throws -> [DroneToolSyncRequest] {
        guard (1 ... DroneLimits.maxSyncChunkBytes).contains(maxChunkBytes) else {
            throw DroneGitBundleSyncError.chunkValidationFailed("maxChunkBytes out of bounds")
        }
        guard (1 ... DroneLimits.maxToolSyncTotalBytes).contains(maxTotalBytes) else {
            throw DroneGitBundleSyncError.chunkValidationFailed("maxTotalBytes out of bounds")
        }
        try DroneGitBundleSyncValidation.validateWorkspaceId(request.workspaceId)
        try DroneGitBundleSyncValidation.validateSHA(request.tip)
        try DroneGitBundleSyncValidation.validateBaseRef(request.baseRef)

        let totalCount = request.bundle.count
        guard totalCount > 0 else {
            throw DroneGitBundleSyncError.chunkValidationFailed("bundle payload must not be empty")
        }
        guard totalCount <= maxTotalBytes else {
            throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: totalCount, limitBytes: maxTotalBytes)
        }
        if let declaredTotal = request.totalBytes, declaredTotal != totalCount {
            throw DroneGitBundleSyncError.chunkTotalBytesMismatch(expected: declaredTotal, actual: totalCount)
        }

        let computedSHA256 = DroneGitBundleSyncValidation.sha256Hex(request.bundle)
        if let declaredSHA = request.bundleSHA256 {
            try DroneGitBundleSyncValidation.validateSHA256(declaredSHA)
            guard declaredSHA == computedSHA256 else {
                throw DroneGitBundleSyncError.checksumMismatch(expected: declaredSHA, actual: computedSHA256)
            }
        }

        let chunkCount = (totalCount + maxChunkBytes - 1) / maxChunkBytes
        guard chunkCount <= DroneLimits.maxSyncChunks else {
            throw DroneGitBundleSyncError.transferLimitExceeded
        }
        let resolvedTransferId = chunkCount > 1 ? (transferId ?? request.transferId ?? UUID()) : (transferId ?? request.transferId)
        let baseIndex = request.bundle.startIndex
        var chunks: [DroneToolSyncRequest] = []
        chunks.reserveCapacity(chunkCount)

        for index in 0 ..< chunkCount {
            let start = baseIndex + index * maxChunkBytes
            let end = min(start + maxChunkBytes, request.bundle.endIndex)
            let chunk = DroneToolSyncRequest(
                workspaceId: request.workspaceId, bundle: Data(request.bundle[start ..< end]),
                tip: request.tip, baseRef: request.baseRef, compression: request.compression,
                transferId: resolvedTransferId, chunkIndex: index, totalChunks: chunkCount,
                totalBytes: totalCount, bundleSHA256: computedSHA256
            )
            try validateWireChunk(chunk)
            chunks.append(chunk)
        }
        return chunks
    }

    /// One-shot reassembly of a complete ordered list of `DroneToolSyncRequest` chunks.
    static func reassemble(
        _ chunks: [DroneToolSyncRequest],
        maxTotalBytes: Int = DroneLimits.maxToolSyncTotalBytes
    ) throws -> DroneSyncReassembledTransfer {
        guard !chunks.isEmpty else { throw DroneGitBundleSyncError.chunkValidationFailed("no chunks provided") }
        var reassembler = Reassembler(
            maxConcurrentTransfers: 1, maxTransferBytes: maxTotalBytes, maxTotalBufferedBytes: maxTotalBytes
        )
        for (offset, chunk) in chunks.enumerated() {
            switch try reassembler.receive(chunk) {
            case .needsMoreChunks:
                guard offset < chunks.count - 1 else {
                    throw DroneGitBundleSyncError.chunkValidationFailed("incomplete chunk sequence")
                }
            case .completed(let transfer):
                guard offset == chunks.count - 1 else {
                    throw DroneGitBundleSyncError.chunkValidationFailed("trailing chunks after completion")
                }
                return transfer
            }
        }
        throw DroneGitBundleSyncError.chunkValidationFailed("incomplete chunk sequence")
    }

    private static func validateWireChunk(_ chunk: DroneToolSyncRequest) throws {
        do { try DroneToolValidation.validate(sync: chunk) } catch {
            throw DroneGitBundleSyncError.chunkValidationFailed("\(error)")
        }
    }

    /// Bounded streaming reassembler for multi-chunk `toolSync` transfers.
    struct Reassembler: Sendable {
        private struct ActiveTransfer: Sendable {
            let workspaceId: String
            let tip: String
            let baseRef: String?
            let compression: DroneBundleCompression
            let totalChunks: Int
            let expectedTotalBytes: Int?
            let expectedSHA256: String?
            let startedAt: TimeInterval
            var nextChunkIndex: Int
            var buffer: Data
        }

        let maxConcurrentTransfers: Int
        let maxTransferBytes: Int
        let maxTotalBufferedBytes: Int
        let transferTimeout: TimeInterval

        private var transfers: [UUID: ActiveTransfer] = [:]
        private(set) var bufferedByteCount = 0

        init(
            maxConcurrentTransfers: Int = 4,
            maxTransferBytes: Int = DroneLimits.maxToolSyncTotalBytes,
            maxTotalBufferedBytes: Int = DroneLimits.maxToolSyncTotalBytes,
            transferTimeout: TimeInterval = 300
        ) {
            self.maxConcurrentTransfers = max(1, maxConcurrentTransfers)
            self.maxTransferBytes = min(DroneLimits.maxToolSyncTotalBytes, max(1, maxTransferBytes))
            self.maxTotalBufferedBytes = max(self.maxTransferBytes, maxTotalBufferedBytes)
            self.transferTimeout = max(1, transferTimeout)
        }

        var activeTransferCount: Int { transfers.count }

        mutating func pruneExpired(now: TimeInterval = Date().timeIntervalSince1970) {
            let expiredIds = transfers.compactMap { id, transfer in
                (now - transfer.startedAt >= transferTimeout) ? id : nil
            }
            for id in expiredIds { removeTransfer(id: id) }
        }

        mutating func cancel(transferId: UUID) { removeTransfer(id: transferId) }

        mutating func receive(
            _ chunk: DroneToolSyncRequest,
            now: TimeInterval = Date().timeIntervalSince1970
        ) throws -> DroneSyncReassemblyStep {
            pruneExpired(now: now)
            try validateIncomingChunk(chunk)
            if chunk.totalChunks == 1 {
                guard chunk.chunkIndex == 0 else {
                    throw DroneGitBundleSyncError.chunkOutOfOrder(expected: 0, received: chunk.chunkIndex)
                }
                return .completed(try finalizeTransfer(
                    workspaceId: chunk.workspaceId, tip: chunk.tip, baseRef: chunk.baseRef,
                    compression: chunk.compression, data: chunk.bundle,
                    expectedTotalBytes: chunk.totalBytes, expectedSHA256: chunk.bundleSHA256,
                    transferId: chunk.transferId, chunkCount: 1
                ))
            }
            guard let transferId = chunk.transferId else {
                throw DroneGitBundleSyncError.chunkValidationFailed("missing transfer_id")
            }
            if chunk.chunkIndex == 0 {
                return try startMultiChunkTransfer(chunk, transferId: transferId, now: now)
            }
            return try appendMultiChunk(chunk, transferId: transferId)
        }

        private func validateIncomingChunk(_ chunk: DroneToolSyncRequest) throws {
            do { try DroneToolValidation.validate(sync: chunk) } catch {
                throw DroneGitBundleSyncError.chunkValidationFailed("\(error)")
            }
            try DroneGitBundleSyncValidation.validateWorkspaceId(chunk.workspaceId)
            try DroneGitBundleSyncValidation.validateSHA(chunk.tip)
            try DroneGitBundleSyncValidation.validateBaseRef(chunk.baseRef)
            if let sha = chunk.bundleSHA256 { try DroneGitBundleSyncValidation.validateSHA256(sha) }
            if let totalBytes = chunk.totalBytes, totalBytes > maxTransferBytes {
                throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: totalBytes, limitBytes: maxTransferBytes)
            }
            guard chunk.bundle.count <= maxTransferBytes else {
                throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: chunk.bundle.count, limitBytes: maxTransferBytes)
            }
        }

        private mutating func startMultiChunkTransfer(
            _ chunk: DroneToolSyncRequest,
            transferId: UUID,
            now: TimeInterval
        ) throws -> DroneSyncReassemblyStep {
            guard transfers[transferId] == nil else { throw DroneGitBundleSyncError.chunkTransferMismatch }
            guard transfers.count < maxConcurrentTransfers else { throw DroneGitBundleSyncError.transferLimitExceeded }
            if let declaredTotal = chunk.totalBytes, chunk.bundle.count > declaredTotal {
                throw DroneGitBundleSyncError.chunkTotalBytesMismatch(expected: declaredTotal, actual: chunk.bundle.count)
            }
            try ensureBufferCapacity(adding: chunk.bundle.count)
            // Reserve conservatively so an untrusted totalBytes header cannot force huge allocation.
            var buffer = Data()
            buffer.reserveCapacity(max(chunk.bundle.count, min(chunk.totalBytes ?? chunk.bundle.count, 1_048_576)))
            buffer.append(chunk.bundle)
            transfers[transferId] = ActiveTransfer(
                workspaceId: chunk.workspaceId, tip: chunk.tip, baseRef: chunk.baseRef,
                compression: chunk.compression, totalChunks: chunk.totalChunks,
                expectedTotalBytes: chunk.totalBytes, expectedSHA256: chunk.bundleSHA256,
                startedAt: now, nextChunkIndex: 1, buffer: buffer
            )
            bufferedByteCount += chunk.bundle.count
            return .needsMoreChunks(DroneToolSyncChunkAck(transferId: transferId, chunkIndex: 0, receivedBytes: buffer.count))
        }

        private mutating func appendMultiChunk(_ chunk: DroneToolSyncRequest, transferId: UUID) throws -> DroneSyncReassemblyStep {
            guard var transfer = transfers[transferId] else { throw DroneGitBundleSyncError.chunkTransferMismatch }
            guard transfer.workspaceId == chunk.workspaceId, transfer.tip == chunk.tip,
                  transfer.baseRef == chunk.baseRef, transfer.compression == chunk.compression,
                  transfer.totalChunks == chunk.totalChunks, transfer.expectedTotalBytes == chunk.totalBytes,
                  transfer.expectedSHA256 == chunk.bundleSHA256
            else {
                removeTransfer(id: transferId)
                throw DroneGitBundleSyncError.chunkTransferMismatch
            }
            guard chunk.chunkIndex == transfer.nextChunkIndex else {
                throw DroneGitBundleSyncError.chunkOutOfOrder(expected: transfer.nextChunkIndex, received: chunk.chunkIndex)
            }
            let (newSize, overflow) = transfer.buffer.count.addingReportingOverflow(chunk.bundle.count)
            guard !overflow, newSize <= maxTransferBytes else {
                removeTransfer(id: transferId)
                throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: overflow ? Int.max : newSize, limitBytes: maxTransferBytes)
            }
            if let expectedTotal = transfer.expectedTotalBytes, newSize > expectedTotal {
                removeTransfer(id: transferId)
                throw DroneGitBundleSyncError.chunkTotalBytesMismatch(expected: expectedTotal, actual: newSize)
            }
            do { try ensureBufferCapacity(adding: chunk.bundle.count) } catch {
                removeTransfer(id: transferId)
                throw error
            }
            transfer.buffer.append(chunk.bundle)
            transfer.nextChunkIndex += 1
            bufferedByteCount += chunk.bundle.count
            if chunk.chunkIndex < transfer.totalChunks - 1 {
                transfers[transferId] = transfer
                return .needsMoreChunks(DroneToolSyncChunkAck(
                    transferId: transferId, chunkIndex: chunk.chunkIndex, receivedBytes: transfer.buffer.count
                ))
            }
            transfers.removeValue(forKey: transferId)
            bufferedByteCount -= transfer.buffer.count
            return .completed(try finalizeTransfer(
                workspaceId: transfer.workspaceId, tip: transfer.tip, baseRef: transfer.baseRef,
                compression: transfer.compression, data: transfer.buffer,
                expectedTotalBytes: transfer.expectedTotalBytes, expectedSHA256: transfer.expectedSHA256,
                transferId: transferId, chunkCount: transfer.totalChunks
            ))
        }

        private func finalizeTransfer(
            workspaceId: String, tip: String, baseRef: String?, compression: DroneBundleCompression,
            data: Data, expectedTotalBytes: Int?, expectedSHA256: String?, transferId: UUID?, chunkCount: Int
        ) throws -> DroneSyncReassembledTransfer {
            if let expectedTotalBytes, data.count != expectedTotalBytes {
                throw DroneGitBundleSyncError.chunkTotalBytesMismatch(expected: expectedTotalBytes, actual: data.count)
            }
            let digest = DroneGitBundleSyncValidation.sha256Hex(data)
            if let expectedSHA256, expectedSHA256 != digest {
                throw DroneGitBundleSyncError.checksumMismatch(expected: expectedSHA256, actual: digest)
            }
            return DroneSyncReassembledTransfer(
                workspaceId: workspaceId, tip: tip, baseRef: baseRef, compression: compression,
                bundleData: data, bundleSHA256: digest, transferId: transferId, chunkCount: chunkCount
            )
        }

        private func ensureBufferCapacity(adding bytes: Int) throws {
            let (newTotal, overflow) = bufferedByteCount.addingReportingOverflow(bytes)
            guard !overflow, newTotal <= maxTotalBufferedBytes else {
                throw DroneGitBundleSyncError.transferLimitExceeded
            }
        }

        private mutating func removeTransfer(id: UUID) {
            if let removed = transfers.removeValue(forKey: id) { bufferedByteCount -= removed.buffer.count }
        }
    }
}

// MARK: - macOS Process-Backed Zstd Codec & Git Bundle Builder / Planner

#if os(macOS)

/// Bounded Zstandard compress/decompress codec invoking `/opt/homebrew/bin/zstd`
/// (with `/usr/local/bin/zstd`, `/usr/bin/zstd`, `PATH`, and `/usr/bin/env zstd`
/// fallback). Enforces strict input/output byte limits and timeouts.
struct DroneZstdCodec: Sendable {
    static let defaultCompressionLevel = 3
    static let defaultTimeoutSeconds: TimeInterval = 120
    private static let candidatePaths = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]

    let executableURL: URL?
    let compressionLevel: Int
    let timeoutSeconds: TimeInterval

    init(
        executableURL: URL? = nil,
        compressionLevel: Int = Self.defaultCompressionLevel,
        timeoutSeconds: TimeInterval = Self.defaultTimeoutSeconds
    ) {
        self.executableURL = executableURL
        self.compressionLevel = min(19, max(1, compressionLevel))
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    static func locateExecutable() -> URL? {
        DroneSyncExecutableResolver.locate(candidates: candidatePaths, binaryName: "zstd")
    }

    func compress(
        _ data: Data,
        maxInputBytes: Int = DroneLimits.maxToolSyncTotalBytes,
        maxOutputBytes: Int = DroneLimits.maxToolSyncTotalBytes
    ) throws -> Data {
        guard maxInputBytes >= 1, maxOutputBytes >= 1 else {
            throw DroneGitBundleSyncError.bundleTooLarge(
                actualBytes: data.count, limitBytes: max(0, min(maxInputBytes, maxOutputBytes))
            )
        }
        guard data.count <= maxInputBytes else {
            throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: data.count, limitBytes: maxInputBytes)
        }
        let output = try runZstd(
            input: data, inputFileName: "input.raw",
            arguments: ["--compress", "--check", "--stdout", "--no-progress", "--quiet", "-\(compressionLevel)", "--"],
            maxOutputBytes: maxOutputBytes,
            failure: { DroneGitBundleSyncError.compressionFailed($0) }
        )
        try DroneGitBundleHeader.verifyZstdHeader(output, maxBytes: maxOutputBytes)
        return output
    }

    func decompress(
        _ data: Data,
        maxInputBytes: Int = DroneLimits.maxToolSyncTotalBytes,
        maxOutputBytes: Int = DroneLimits.maxToolSyncTotalBytes
    ) throws -> Data {
        guard maxInputBytes >= 1, maxOutputBytes >= 1 else {
            throw DroneGitBundleSyncError.bundleTooLarge(
                actualBytes: data.count, limitBytes: max(0, min(maxInputBytes, maxOutputBytes))
            )
        }
        try DroneGitBundleHeader.verifyZstdHeader(data, maxBytes: maxInputBytes)
        return try runZstd(
            input: data, inputFileName: "input.zst",
            arguments: ["--decompress", "--stdout", "--no-progress", "--quiet", "--"],
            maxOutputBytes: maxOutputBytes,
            failure: { DroneGitBundleSyncError.decompressionFailed($0) }
        )
    }

    private func runZstd(
        input: Data,
        inputFileName: String,
        arguments: [String],
        maxOutputBytes: Int,
        failure: (String) -> DroneGitBundleSyncError
    ) throws -> Data {
        let invocation = try DroneSyncExecutableResolver.resolve(
            explicit: executableURL, candidates: Self.candidatePaths,
            binaryName: "zstd", unavailableError: .zstdUnavailable
        )
        return try DroneSyncTempDirectory.withTemporaryDirectory { tempDir in
            let inputFile = tempDir.appendingPathComponent(inputFileName)
            try DroneSyncTempDirectory.writePrivateFile(input, to: inputFile)
            let result = try DroneSyncSubprocess.run(
                executableURL: invocation.executableURL,
                arguments: invocation.prefixArguments + arguments + [inputFile.path],
                currentDirectoryURL: tempDir, environment: DroneSyncSubprocess.sanitizedEnvironment(),
                maxStdoutBytes: maxOutputBytes, timeoutSeconds: timeoutSeconds, commandLabel: "zstd"
            )
            if result.exitCode == 127 && invocation.usedEnvFallback {
                throw DroneGitBundleSyncError.zstdUnavailable
            }
            guard result.terminationReason == .exit, result.exitCode == 0 else {
                let message = DroneSyncSubprocess.trimmedErrorMessage(result.standardError)
                throw failure(message.isEmpty ? "zstd exited with status \(result.exitCode)" : message)
            }
            return result.standardOutput
        }
    }
}

/// Pilot-side Git bundle builder and ref tracker (§2 & §6).
struct DroneGitBundleBuilder: Sendable {
    static let defaultCommandTimeoutSeconds: TimeInterval = 120
    private static let maxGitControlOutputBytes = 1_048_576
    /// Prefer `/usr/bin/git` (Apple Git) before Homebrew/local installs because
    /// upstream git 2.46.0 segfaults on `git bundle list-heads` outside a repository.
    private static let candidatePaths = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]

    let maxRawBundleBytes: Int
    let maxWireBundleBytes: Int
    let gitExecutableURL: URL?
    let zstdCodec: DroneZstdCodec
    let commandTimeoutSeconds: TimeInterval

    init(
        maxRawBundleBytes: Int = DroneLimits.maxToolSyncTotalBytes,
        maxWireBundleBytes: Int = DroneLimits.maxToolSyncTotalBytes,
        gitExecutableURL: URL? = nil,
        zstdCodec: DroneZstdCodec = DroneZstdCodec(),
        commandTimeoutSeconds: TimeInterval = Self.defaultCommandTimeoutSeconds
    ) {
        self.maxRawBundleBytes = max(1, maxRawBundleBytes)
        self.maxWireBundleBytes = max(1, maxWireBundleBytes)
        self.gitExecutableURL = gitExecutableURL
        self.zstdCodec = zstdCodec
        self.commandTimeoutSeconds = max(1, commandTimeoutSeconds)
    }

    static func locateGitExecutable() -> URL? {
        DroneSyncExecutableResolver.locate(candidates: candidatePaths, binaryName: "git")
    }

    /// Resolves `HEAD` commit SHA in `repoURL`.
    func resolveHeadTip(repoURL: URL) throws -> String {
        let canonicalRepo = try verifyGitRepository(repoURL)
        let result = try runGit(in: canonicalRepo, arguments: ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])
        guard result.exitCode == 0 else { throw DroneGitBundleSyncError.missingHeadRef }
        let sha = DroneSyncSubprocess.trimmedErrorMessage(result.standardOutput)
        try DroneGitBundleSyncValidation.validateSHA(sha)
        return sha
    }

    /// Resolves the last acked SHA from `refs/sync/<workspace_id>`, or `nil` if never synced.
    func resolveBaseRef(repoURL: URL, workspaceId: String) throws -> String? {
        let refName = try DroneGitBundleSyncValidation.syncRefName(for: workspaceId)
        let canonicalRepo = try verifyGitRepository(repoURL)
        let result = try runGit(in: canonicalRepo, arguments: ["rev-parse", "--verify", "--quiet", "\(refName)^{commit}"])
        guard result.exitCode == 0 else { return nil }
        let sha = DroneSyncSubprocess.trimmedErrorMessage(result.standardOutput)
        guard !sha.isEmpty else { return nil }
        try DroneGitBundleSyncValidation.validateSHA(sha)
        return sha
    }

    /// Updates `refs/sync/<workspace_id>` in `repoURL` to `tip` after a drone acks sync.
    func recordAckedSync(repoURL: URL, workspaceId: String, tip: String) throws {
        let refName = try DroneGitBundleSyncValidation.syncRefName(for: workspaceId)
        try DroneGitBundleSyncValidation.validateSHA(tip)
        let canonicalRepo = try verifyGitRepository(repoURL)
        let verifyCommit = try runGit(in: canonicalRepo, arguments: ["rev-parse", "--verify", "--quiet", "\(tip)^{commit}"])
        guard verifyCommit.exitCode == 0 else {
            throw DroneGitBundleSyncError.gitCommandFailed(
                command: "git rev-parse", exitCode: verifyCommit.exitCode,
                stderr: "commit \(tip) not found in repository"
            )
        }
        let update = try runGit(in: canonicalRepo, arguments: ["update-ref", "--", refName, tip])
        try requireGitSuccess(update, command: "git update-ref")
    }

    /// Deletes `refs/sync/<workspace_id>` if present so the next sync ships a full bundle.
    func clearAckedSync(repoURL: URL, workspaceId: String) throws {
        let refName = try DroneGitBundleSyncValidation.syncRefName(for: workspaceId)
        let canonicalRepo = try verifyGitRepository(repoURL)
        guard try resolveBaseRef(repoURL: canonicalRepo, workspaceId: workspaceId) != nil else { return }
        let delete = try runGit(in: canonicalRepo, arguments: ["update-ref", "-d", "--", refName])
        try requireGitSuccess(delete, command: "git update-ref -d")
    }

    /// Plans and builds a full or delta bundle for `workspaceId` using `compression`.
    /// Returns `.upToDate` when `refs/sync/<workspace_id>` already matches `HEAD`.
    func buildSyncPlan(
        repoURL: URL,
        workspaceId: String,
        compression: DroneBundleCompression,
        forceFullBundle: Bool = false
    ) throws -> DroneGitBundleSyncPlan {
        try DroneGitBundleSyncValidation.validateWorkspaceId(workspaceId)
        let canonicalRepo = try verifyGitRepository(repoURL)
        let headTip = try resolveHeadTip(repoURL: canonicalRepo)
        let resolvedBaseRef = forceFullBundle ? nil : try resolveBaseRef(repoURL: canonicalRepo, workspaceId: workspaceId)

        if let resolvedBaseRef, resolvedBaseRef == headTip {
            return .upToDate(workspaceId: workspaceId, tip: headTip, baseRef: resolvedBaseRef)
        }

        let (effectiveBaseRef, rawData, header) = try createRawBundle(
            in: canonicalRepo, headTip: headTip, baseRef: resolvedBaseRef
        )
        let wireData: Data
        switch compression {
        case .none:
            guard rawData.count <= maxWireBundleBytes else {
                throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: rawData.count, limitBytes: maxWireBundleBytes)
            }
            wireData = rawData
        case .lzfse:
            wireData = try lzfse(rawData, encode: true, maximumBytes: maxWireBundleBytes)
        case .zstd:
            wireData = try zstdCodec.compress(
                rawData, maxInputBytes: maxRawBundleBytes, maxOutputBytes: maxWireBundleBytes
            )
        }
        return .sync(DronePreparedGitBundle(
            workspaceId: workspaceId, tip: headTip, baseRef: effectiveBaseRef,
            compression: compression, rawBundleByteCount: rawData.count,
            wireBundleData: wireData, wireBundleSHA256: DroneGitBundleSyncValidation.sha256Hex(wireData),
            objectCount: Int(header.packObjectCount)
        ))
    }

    /// Decompresses a wire bundle payload if needed and verifies its Git bundle header.
    private func lzfse(_ input: Data, encode: Bool, maximumBytes: Int) throws -> Data {
        try DroneSyncTempDirectory.withTemporaryDirectory { directory in
            let output = directory.appendingPathComponent("bundle.stream")
            try DroneBundleLZFSE.transform(input, writingTo: output, encode: encode, maximumBytes: maximumBytes)
            return try Data(contentsOf: output, options: .alwaysMapped)
        }
    }

    func decompressBundleIfNeeded(_ wireData: Data, compression: DroneBundleCompression) throws -> Data {
        switch compression {
        case .none:
            _ = try DroneGitBundleHeader.verifyBundleHeader(wireData, maxBytes: maxRawBundleBytes)
            return wireData
        case .lzfse:
            let raw = try lzfse(wireData, encode: false, maximumBytes: maxRawBundleBytes)
            _ = try DroneGitBundleHeader.verifyBundleHeader(raw, maxBytes: maxRawBundleBytes)
            return raw
        case .zstd:
            let raw = try zstdCodec.decompress(
                wireData, maxInputBytes: maxWireBundleBytes, maxOutputBytes: maxRawBundleBytes
            )
            _ = try DroneGitBundleHeader.verifyBundleHeader(raw, maxBytes: maxRawBundleBytes)
            return raw
        }
    }

    /// Extracts the advertised `HEAD` SHA from `bundleData` via `git bundle list-heads`
    /// on an isolated temp file without applying the bundle.
    func inspectBundleTip(bundleData: Data, compression: DroneBundleCompression = .none) throws -> String {
        let rawData = try decompressBundleIfNeeded(bundleData, compression: compression)
        let parsedHeader = try DroneGitBundleHeader.verifyBundleHeader(rawData, maxBytes: maxRawBundleBytes)
        let listOutput: Data = try DroneSyncTempDirectory.withTemporaryDirectory { tempDir in
            let bundleFile = tempDir.appendingPathComponent("inspect.bundle")
            try DroneSyncTempDirectory.writePrivateFile(rawData, to: bundleFile)
            let direct = try runGit(in: nil, workingDirectory: tempDir, arguments: ["bundle", "list-heads", bundleFile.path])
            if direct.terminationReason == .exit && direct.exitCode == 0 { return direct.standardOutput }
            // Work around upstream git 2.46.0 segfault outside a repo when an affected git is injected.
            if direct.terminationReason == .uncaughtSignal || direct.exitCode == 139 {
                return try runListHeadsInScratchRepo(
                    bundleFile: bundleFile, tempDir: tempDir, objectFormat: parsedHeader.objectFormat
                )
            }
            throw DroneGitBundleSyncError.gitCommandFailed(
                command: "git bundle list-heads", exitCode: direct.exitCode,
                stderr: DroneSyncSubprocess.trimmedErrorMessage(direct.standardError)
            )
        }
        let tip = try parseHeadTipFromListHeads(listOutput)
        if let headerTip = parsedHeader.headTip, headerTip != tip {
            throw DroneGitBundleSyncError.tipMismatch(expected: headerTip, actual: tip)
        }
        return tip
    }

    static func inspectBundleTip(bundleData: Data, compression: DroneBundleCompression = .none) throws -> String {
        try DroneGitBundleBuilder().inspectBundleTip(bundleData: bundleData, compression: compression)
    }

    /// Verifies that `bundleData` advertises `expectedTip` as its `HEAD` SHA (§2 `tip_mismatch`).
    @discardableResult
    func verifyTipMatches(
        expectedTip: String,
        bundleData: Data,
        compression: DroneBundleCompression = .none
    ) throws -> String {
        try DroneGitBundleSyncValidation.validateSHA(expectedTip)
        let actualTip = try inspectBundleTip(bundleData: bundleData, compression: compression)
        guard actualTip == expectedTip else {
            throw DroneGitBundleSyncError.tipMismatch(expected: expectedTip, actual: actualTip)
        }
        return actualTip
    }

    private func createRawBundle(
        in canonicalRepo: URL,
        headTip: String,
        baseRef: String?
    ) throws -> (effectiveBaseRef: String?, data: Data, header: DroneGitBundleHeader) {
        var effectiveBaseRef = baseRef
        if let base = effectiveBaseRef {
            try DroneGitBundleSyncValidation.validateSHA(base)
            let countResult = try runGit(in: canonicalRepo, arguments: ["rev-list", "--count", "\(base)..HEAD"])
            if countResult.exitCode == 0 {
                let countText = DroneSyncSubprocess.trimmedErrorMessage(countResult.standardOutput)
                if let commitCount = Int(countText), commitCount == 0 {
                    // HEAD is an ancestor of baseRef (e.g., rollback); ship a full bundle.
                    effectiveBaseRef = nil
                }
            } else {
                effectiveBaseRef = nil
            }
        }

        let revisionArg = effectiveBaseRef.map { "\($0)..HEAD" } ?? "HEAD"
        let rawData: Data = try DroneSyncTempDirectory.withTemporaryDirectory { tempDir in
            let bundleFile = tempDir.appendingPathComponent("sync.bundle")
            let createResult = try runGit(
                in: canonicalRepo,
                arguments: ["bundle", "create", "--quiet", bundleFile.path, revisionArg]
            )
            try requireGitSuccess(createResult, command: "git bundle create")
            return try readBoundedFile(at: bundleFile, maxBytes: maxRawBundleBytes)
        }

        let header = try DroneGitBundleHeader.verifyBundleHeader(rawData, maxBytes: maxRawBundleBytes)
        guard let advertisedTip = header.headTip else { throw DroneGitBundleSyncError.missingHeadRef }
        guard advertisedTip == headTip else {
            throw DroneGitBundleSyncError.tipMismatch(expected: headTip, actual: advertisedTip)
        }
        return (effectiveBaseRef, rawData, header)
    }

    private func readBoundedFile(at url: URL, maxBytes: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw DroneGitBundleSyncError.invalidBundleHeader }
        if let fileSize = values.fileSize, fileSize > maxBytes {
            throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: fileSize, limitBytes: maxBytes)
        }
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count <= maxBytes else {
            throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: data.count, limitBytes: maxBytes)
        }
        return data
    }

    private func runListHeadsInScratchRepo(
        bundleFile: URL,
        tempDir: URL,
        objectFormat: DroneGitBundleHeader.ObjectFormat
    ) throws -> Data {
        let scratchRepo = tempDir.appendingPathComponent("inspect.git", isDirectory: true)
        var initArgs = ["init", "--bare", "--quiet"]
        if objectFormat == .sha256 { initArgs.append("--object-format=sha256") }
        initArgs.append(scratchRepo.path)
        try requireGitSuccess(try runGit(in: nil, workingDirectory: tempDir, arguments: initArgs), command: "git init --bare")
        let listResult = try runGit(in: scratchRepo, arguments: ["bundle", "list-heads", bundleFile.path])
        try requireGitSuccess(listResult, command: "git bundle list-heads")
        return listResult.standardOutput
    }

    private func parseHeadTipFromListHeads(_ output: Data) throws -> String {
        for rawLine in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let space = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let sha = String(line[..<space])
            if line[line.index(after: space)...].trimmingCharacters(in: .whitespaces) == "HEAD" {
                try DroneGitBundleSyncValidation.validateSHA(sha)
                return sha
            }
        }
        throw DroneGitBundleSyncError.missingHeadRef
    }

    private func verifyGitRepository(_ repoURL: URL) throws -> URL {
        guard repoURL.isFileURL else {
            throw DroneGitBundleSyncError.invalidRepository("repository URL must be a file URL")
        }
        let canonical = repoURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw DroneGitBundleSyncError.invalidRepository("repository directory does not exist") }
        let check = try runGit(in: canonical, arguments: ["rev-parse", "--git-dir"])
        guard check.terminationReason == .exit, check.exitCode == 0 else {
            throw DroneGitBundleSyncError.invalidRepository("not a git repository")
        }
        return canonical
    }

    private func runGit(
        in repoURL: URL?,
        workingDirectory: URL? = nil,
        arguments: [String]
    ) throws -> DroneSyncSubprocessResult {
        let invocation = try DroneSyncExecutableResolver.resolve(
            explicit: gitExecutableURL, candidates: Self.candidatePaths,
            binaryName: "git", unavailableError: .gitUnavailable
        )
        var fullArgs = invocation.prefixArguments
        if let repoURL { fullArgs += ["-C", repoURL.path] }
        fullArgs += ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"]
        fullArgs += arguments

        let result = try DroneSyncSubprocess.run(
            executableURL: invocation.executableURL, arguments: fullArgs,
            currentDirectoryURL: workingDirectory ?? repoURL,
            environment: DroneSyncSubprocess.sanitizedGitEnvironment(),
            maxStdoutBytes: Self.maxGitControlOutputBytes, timeoutSeconds: commandTimeoutSeconds,
            commandLabel: "git"
        )
        if result.exitCode == 127 && invocation.usedEnvFallback { throw DroneGitBundleSyncError.gitUnavailable }
        return result
    }

    private func requireGitSuccess(_ result: DroneSyncSubprocessResult, command: String) throws {
        guard result.terminationReason == .exit, result.exitCode == 0 else {
            throw DroneGitBundleSyncError.gitCommandFailed(
                command: command, exitCode: result.exitCode,
                stderr: DroneSyncSubprocess.trimmedErrorMessage(result.standardError)
            )
        }
    }
}

/// High-level Pilot-side worktree sync planner composing `DroneGitBundleBuilder`,
/// `DroneBundleCompressionPolicy`, and `DroneSyncChunker`.
struct DroneGitBundleSyncPlanner: Sendable {
    let builder: DroneGitBundleBuilder
    let chunker: DroneSyncChunker

    init(builder: DroneGitBundleBuilder = DroneGitBundleBuilder(), chunker: DroneSyncChunker = DroneSyncChunker()) {
        self.builder = builder
        self.chunker = chunker
    }

    func syncRefName(for workspaceId: String) throws -> String {
        try DroneGitBundleSyncValidation.syncRefName(for: workspaceId)
    }

    func resolveHeadTip(repoURL: URL) throws -> String { try builder.resolveHeadTip(repoURL: repoURL) }

    func resolveBaseRef(repoURL: URL, workspaceId: String) throws -> String? {
        try builder.resolveBaseRef(repoURL: repoURL, workspaceId: workspaceId)
    }

    func recordAckedSync(repoURL: URL, workspaceId: String, tip: String) throws {
        try builder.recordAckedSync(repoURL: repoURL, workspaceId: workspaceId, tip: tip)
    }

    func clearAckedSync(repoURL: URL, workspaceId: String) throws {
        try builder.clearAckedSync(repoURL: repoURL, workspaceId: workspaceId)
    }

    func planSync(
        repoURL: URL,
        workspaceId: String,
        compression: DroneBundleCompression,
        forceFullBundle: Bool = false
    ) throws -> DroneGitBundleSyncPlan {
        try builder.buildSyncPlan(
            repoURL: repoURL, workspaceId: workspaceId,
            compression: compression, forceFullBundle: forceFullBundle
        )
    }

    func planSync(
        repoURL: URL,
        workspaceId: String,
        linkClass: DroneLinkClass,
        droneAdvertisedCompression: DroneBundleCompression = .none,
        forceFullBundle: Bool = false
    ) throws -> DroneGitBundleSyncPlan {
        let compression = DroneBundleCompressionPolicy.compression(
            for: linkClass, droneAdvertised: droneAdvertisedCompression
        )
        return try planSync(
            repoURL: repoURL, workspaceId: workspaceId,
            compression: compression, forceFullBundle: forceFullBundle
        )
    }

    func planSync(
        repoURL: URL,
        workspaceId: String,
        benchmark: DroneThroughputBenchmarkResult?,
        now: Date = Date(),
        droneAdvertisedCompression: DroneBundleCompression = .none,
        forceFullBundle: Bool = false
    ) throws -> DroneGitBundleSyncPlan {
        let compression = DroneBundleCompressionPolicy.compression(
            for: benchmark, now: now, droneAdvertised: droneAdvertisedCompression
        )
        return try planSync(
            repoURL: repoURL, workspaceId: workspaceId,
            compression: compression, forceFullBundle: forceFullBundle
        )
    }

    func prepareChunks(for prepared: DronePreparedGitBundle, transferId: UUID? = nil) throws -> [DroneToolSyncRequest] {
        try chunker.split(prepared.makeSyncRequest(transferId: transferId), transferId: transferId)
    }

    func inspectBundleTip(bundleData: Data, compression: DroneBundleCompression = .none) throws -> String {
        try builder.inspectBundleTip(bundleData: bundleData, compression: compression)
    }

    func decompressBundleIfNeeded(_ wireData: Data, compression: DroneBundleCompression) throws -> Data {
        try builder.decompressBundleIfNeeded(wireData, compression: compression)
    }
}

// MARK: - Private macOS Subprocess & Temp-Directory Support

private struct DroneSyncExecutableInvocation {
    let executableURL: URL
    let prefixArguments: [String]
    let usedEnvFallback: Bool
}

private enum DroneSyncExecutableResolver {
    static func locate(candidates: [String], binaryName: String) -> URL? {
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for directory in pathEnv.split(separator: ":") where !directory.isEmpty {
                let candidate = URL(fileURLWithPath: String(directory), isDirectory: true)
                    .appendingPathComponent(binaryName).path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }

    static func resolve(
        explicit: URL?,
        candidates: [String],
        binaryName: String,
        unavailableError: DroneGitBundleSyncError
    ) throws -> DroneSyncExecutableInvocation {
        if let explicit {
            guard FileManager.default.isExecutableFile(atPath: explicit.path) else { throw unavailableError }
            return DroneSyncExecutableInvocation(executableURL: explicit, prefixArguments: [], usedEnvFallback: false)
        }
        if let located = locate(candidates: candidates, binaryName: binaryName) {
            return DroneSyncExecutableInvocation(executableURL: located, prefixArguments: [], usedEnvFallback: false)
        }
        let envURL = URL(fileURLWithPath: "/usr/bin/env")
        guard FileManager.default.isExecutableFile(atPath: envURL.path) else { throw unavailableError }
        return DroneSyncExecutableInvocation(executableURL: envURL, prefixArguments: [binaryName], usedEnvFallback: true)
    }
}

private struct DroneSyncSubprocessResult: Sendable {
    let exitCode: Int32
    let terminationReason: Process.TerminationReason
    let standardOutput: Data
    let standardError: Data
}

private enum DroneSyncTempDirectory {
    static func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-bundle-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = Darwin.chmod(dir.path, 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }
        return try body(dir)
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        _ = Darwin.chmod(url.path, 0o600)
    }
}

private enum DroneSyncSubprocess {
    private static let maxStderrBytes = 16 * 1_024
    private static let readBufferSize = 64 * 1_024

    static func sanitizedEnvironment() -> [String: String] {
        var env = ["LC_ALL": "C", "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        if let tmpDir = ProcessInfo.processInfo.environment["TMPDIR"], !tmpDir.isEmpty { env["TMPDIR"] = tmpDir }
        return env
    }

    static func sanitizedGitEnvironment() -> [String: String] {
        var env = sanitizedEnvironment()
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_ASKPASS"] = "/usr/bin/true"
        env["GIT_SSH_COMMAND"] = "/usr/bin/false"
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty { env["HOME"] = home }
        return env
    }

    static func trimmedErrorMessage(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String],
        maxStdoutBytes: Int,
        timeoutSeconds: TimeInterval,
        commandLabel: String
    ) throws -> DroneSyncSubprocessResult {
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        try setNonBlocking(stdoutHandle.fileDescriptor)
        try setNonBlocking(stderrHandle.fileDescriptor)

        try process.run()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        var finished = false
        defer {
            if !finished {
                if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
            try? stdoutHandle.close()
            try? stderrHandle.close()
        }

        let deadline = ContinuousClock.now + .milliseconds(Int64(max(1, timeoutSeconds * 1_000)))
        var stdoutData = Data()
        var stderrData = Data()
        var stdoutOpen = true
        var stderrOpen = true
        var scratch = [UInt8](repeating: 0, count: readBufferSize)

        while stdoutOpen || stderrOpen {
            try checkDeadline(deadline, process: process, commandLabel: commandLabel)
            var pollFDs: [pollfd] = []
            if stdoutOpen { pollFDs.append(pollfd(fd: stdoutHandle.fileDescriptor, events: Int16(POLLIN), revents: 0)) }
            if stderrOpen { pollFDs.append(pollfd(fd: stderrHandle.fileDescriptor, events: Int16(POLLIN), revents: 0)) }
            let ready = pollFDs.withUnsafeMutableBufferPointer { buffer in
                Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), pollSliceMilliseconds(until: deadline))
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if stdoutOpen {
                stdoutOpen = try drainPipe(
                    fd: stdoutHandle.fileDescriptor, into: &stdoutData, scratch: &scratch,
                    maxBytes: maxStdoutBytes, enforceHardLimit: true
                )
            }
            if stderrOpen {
                stderrOpen = try drainPipe(
                    fd: stderrHandle.fileDescriptor, into: &stderrData, scratch: &scratch,
                    maxBytes: maxStderrBytes, enforceHardLimit: false
                )
            }
        }

        while process.isRunning {
            try checkDeadline(deadline, process: process, commandLabel: commandLabel)
            Darwin.usleep(2_000)
        }
        process.waitUntilExit()
        finished = true
        return DroneSyncSubprocessResult(
            exitCode: process.terminationStatus, terminationReason: process.terminationReason,
            standardOutput: stdoutData, standardError: stderrData
        )
    }

    private static func setNonBlocking(_ fd: Int32) throws {
        let flags = Darwin.fcntl(fd, F_GETFL)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw DroneGitBundleSyncError.gitCommandFailed(
                command: "fcntl", exitCode: errno, stderr: "failed to configure non-blocking pipe"
            )
        }
    }

    private static func checkDeadline(_ deadline: ContinuousClock.Instant, process: Process, commandLabel: String) throws {
        guard ContinuousClock.now < deadline else {
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGTERM) }
            throw DroneGitBundleSyncError.processTimedOut(command: commandLabel)
        }
    }

    private static func pollSliceMilliseconds(until deadline: ContinuousClock.Instant) -> Int32 {
        let components = ContinuousClock.now.duration(to: deadline).components
        let totalMs = (components.seconds * 1_000) + (components.attoseconds / 1_000_000_000_000_000)
        return Int32(max(1, min(200, totalMs)))
    }

    private static func drainPipe(
        fd: Int32, into data: inout Data, scratch: inout [UInt8], maxBytes: Int, enforceHardLimit: Bool
    ) throws -> Bool {
        while true {
            let bytesRead = Darwin.read(fd, &scratch, scratch.count)
            if bytesRead > 0 {
                let remainingBudget = maxBytes - data.count
                if enforceHardLimit && bytesRead > remainingBudget {
                    throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: data.count + bytesRead, limitBytes: maxBytes)
                }
                let toAppend = min(bytesRead, max(0, remainingBudget))
                if toAppend > 0 {
                    scratch.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            data.append(base.assumingMemoryBound(to: UInt8.self), count: toAppend)
                        }
                    }
                }
            } else if bytesRead == 0 {
                return false
            } else if errno == EINTR {
                continue
            } else {
                return errno == EAGAIN || errno == EWOULDBLOCK
            }
        }
    }
}

#endif
