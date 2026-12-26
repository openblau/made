import Compression
import Darwin
import Foundation

enum DroneBundleLZFSE {
    /// The caller maps the input file. Only one output buffer is allocated regardless of bundle size.
    static func transform(_ input: Data, writingTo url: URL, encode: Bool, maximumBytes: Int) throws {
        guard !input.isEmpty, maximumBytes > 0 else { throw DroneGitBundleSyncError.invalidBundleHeader }
        // Compression can signal END on finalized input without the LZFSE end-of-stream block.
        if !encode, !input.suffix(4).elementsEqual("bvx$".utf8) { throw DroneGitBundleSyncError.corruptBundle }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var completed = false
        defer {
            try? handle.close()
            if !completed { try? FileManager.default.removeItem(at: url) }
        }
        let outputSize = 64 * 1024
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: outputSize)
        defer { output.deallocate() }
        try input.withUnsafeBytes { bytes in
            guard let source = bytes.bindMemory(to: UInt8.self).baseAddress else { throw DroneGitBundleSyncError.invalidBundleHeader }
            var stream = compression_stream(dst_ptr: output, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
            guard compression_stream_init(&stream, encode ? COMPRESSION_STREAM_ENCODE : COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else {
                throw DroneGitBundleSyncError.corruptBundle
            }
            defer { compression_stream_destroy(&stream) }
            var inputOffset = 0
            var written = 0
            while true {
                try Task.checkCancellation()
                if stream.src_size == 0, inputOffset < bytes.count {
                    stream.src_ptr = source.advanced(by: inputOffset)
                    stream.src_size = min(outputSize, bytes.count - inputOffset)
                    inputOffset += stream.src_size
                }
                stream.dst_ptr = output
                stream.dst_size = outputSize
                let before = stream.src_size
                let flag = inputOffset == bytes.count ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let status = compression_stream_process(&stream, flag)
                guard status != COMPRESSION_STATUS_ERROR else { throw DroneGitBundleSyncError.corruptBundle }
                let produced = outputSize - stream.dst_size
                guard produced <= maximumBytes - written else {
                    throw DroneGitBundleSyncError.bundleTooLarge(actualBytes: written + produced, limitBytes: maximumBytes)
                }
                if produced > 0 {
                    try handle.write(contentsOf: Data(bytesNoCopy: output, count: produced, deallocator: .none))
                    written += produced
                }
                if status == COMPRESSION_STATUS_END {
                    guard inputOffset == bytes.count, stream.src_size == 0, written > 0 else { throw DroneGitBundleSyncError.corruptBundle }
                    break
                }
                guard produced > 0 || stream.src_size < before else { throw DroneGitBundleSyncError.corruptBundle }
            }
        }
        try handle.close()
        completed = true
    }
}
