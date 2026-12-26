import Darwin
import Foundation

/// An accepted same-user socket. Read and write callbacks share one serial queue.
/// The descriptor remains owned by this object until all source handlers retire.
final class DroneControlChannel: @unchecked Sendable {
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "app.blau.drone.control.io")
    private var disconnectSource: DispatchSourceRead?
    private var closed = false

    init(_ descriptor: Int32) throws {
        self.descriptor = descriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw DroneWorkerError.operationFailed }
    }

    deinit { _ = Darwin.close(descriptor) }

    func stop() {
        queue.async { [self] in
            closed = true
            disconnectSource?.cancel()
            disconnectSource = nil
            _ = Darwin.shutdown(descriptor, SHUT_RDWR)
        }
    }

    func onDisconnect(_ callback: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard !closed else { callback(); return }
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                var byte: UInt8 = 0
                let count = Darwin.recv(descriptor, &byte, 1, MSG_PEEK)
                if count >= 0 || errno != EINTR && errno != EAGAIN {
                    self.disconnectSource?.cancel()
                    self.disconnectSource = nil
                    callback()
                }
            }
            disconnectSource = source
            source.resume()
        }
    }

    func readRequest() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !closed else { continuation.resume(throwing: DroneWorkerError.operationFailed); return }
                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                var data = Data()
                var finished = false
                func finish(_ result: Result<Data, Error>) {
                    guard !finished else { return }
                    finished = true
                    source.cancel()
                    timer.cancel()
                    continuation.resume(with: result)
                }
                source.setEventHandler {
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    while true {
                        let size = Darwin.read(self.descriptor, &buffer, buffer.count)
                        if size < 0 && errno == EINTR { continue }
                        if size < 0 && errno == EAGAIN { return }
                        guard size > 0 else { finish(.failure(DroneWorkerError.invalidResponse)); return }
                        let part = buffer.prefix(size)
                        let line = part.prefix { $0 != 10 }
                        guard data.count <= DroneControlV2.maximumBytes - line.count else {
                            finish(.failure(DroneControlErrorEnvelope(code: "frame_too_large", message: "Request exceeds 256 KiB")))
                            return
                        }
                        data.append(contentsOf: line)
                        if line.count != size { finish(.success(data)); return }
                    }
                }
                timer.schedule(deadline: .now() + 10)
                timer.setEventHandler { finish(.failure(DroneControlErrorEnvelope(code: "timeout", message: "Request timed out", retryable: true))) }
                timer.resume()
                source.resume()
            }
        }
    }

    func writeFrame(_ data: Data) async throws {
        guard data.count <= DroneControlV2.maximumBytes else { throw DroneWorkerError.invalidResponse }
        var framed = data
        framed.append(10)
        let line = framed
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard !closed else { continuation.resume(throwing: DroneWorkerError.operationFailed); return }
                let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                var offset = 0
                var finished = false
                func finish(_ result: Result<Void, Error>) {
                    guard !finished else { return }
                    finished = true
                    source.cancel()
                    timer.cancel()
                    continuation.resume(with: result)
                }
                source.setEventHandler {
                    while offset < line.count {
                        let written = line.withUnsafeBytes { raw in Darwin.write(self.descriptor, raw.baseAddress!.advanced(by: offset), line.count - offset) }
                        if written < 0 && errno == EINTR { continue }
                        if written < 0 && errno == EAGAIN { return }
                        guard written > 0 else { finish(.failure(DroneWorkerError.operationFailed)); return }
                        offset += written
                    }
                    finish(.success(()))
                }
                timer.schedule(deadline: .now() + 10)
                timer.setEventHandler { finish(.failure(DroneControlErrorEnvelope(code: "backpressure_disconnect", message: "Client stopped reading"))) }
                timer.resume()
                source.resume()
            }
        }
    }
}

enum DroneUnixSocket {
    static func address(for url: URL) throws -> sockaddr_un {
        let path = url.path
        guard path.utf8.count < 104 else { throw DroneWorkerError.unsafeFile }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: Array(path.utf8) + [0])
        }
        return address
    }
}
