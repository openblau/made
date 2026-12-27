import DronePOSIX
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

public enum DroneTransportBackendError: Error, Equatable, Sendable {
    case listenFailed(Int32)
    case connectFailed(Int32)
    case disconnected
    case timedOut
    case invalidFrameLength
    case frameTooLarge
    case ioFailed(Int32)
}

/// 4-byte unsigned big-endian length-prefixed record framing identical to
/// macOS Pilot's `DroneWire` (`DroneLANTransport`).
public enum DroneWireRecordFraming {
    public static let headerSize = 4
    public static let maxHandshakeBytes = 16 * 1_024
    public static let maxFrameBytes = 1_048_576

    public static func encodeFrame(_ payload: Data, maxBytes: Int = maxFrameBytes) throws -> Data {
        guard !payload.isEmpty else { throw DroneTransportBackendError.invalidFrameLength }
        guard payload.count <= maxBytes, let count = UInt32(exactly: payload.count) else {
            throw DroneTransportBackendError.frameTooLarge
        }
        var length = count.bigEndian
        var framed = Data(capacity: headerSize + payload.count)
        withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }

    public static func decodeLength(_ prefix: Data, maxBytes: Int = maxFrameBytes) throws -> Int {
        guard prefix.count == headerSize else { throw DroneTransportBackendError.invalidFrameLength }
        let length = prefix.withUnsafeBytes { raw in
            Int(UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self)))
        }
        guard length > 0 else { throw DroneTransportBackendError.invalidFrameLength }
        guard length <= maxBytes else { throw DroneTransportBackendError.frameTooLarge }
        return length
    }
}

/// Narrow transport abstraction decoupling Drone's Noise IK record layer from
/// Apple's `Network.framework` so Linux uses POSIX TCP sockets with identical
/// wire framing.
public protocol DroneTransportConnection: Sendable {
    func sendRecord(_ payload: Data, timeoutMilliseconds: Int32) throws
    func receiveRecord(maxBytes: Int, timeoutMilliseconds: Int32) throws -> Data
    func close()
}

public protocol DroneTransportListener: Sendable {
    var port: UInt16 { get }
    func accept(timeoutMilliseconds: Int32) throws -> (any DroneTransportConnection)?
    func close()
}

public protocol DroneTransportBackend: Sendable {
    func listen(host: String, port: UInt16) throws -> any DroneTransportListener
    func connect(host: String, port: UInt16, timeoutMilliseconds: Int32) throws -> any DroneTransportConnection
}

/// POSIX TCP implementation of `DroneTransportBackend` supporting IPv4, IPv6,
/// LAN, and Tailscale addresses on both Linux (`MSG_NOSIGNAL`, `SOCK_CLOEXEC`)
/// and Darwin (`SO_NOSIGPIPE`, `FD_CLOEXEC`).
public final class DronePOSIXTCPConnection: DroneTransportConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    public init(descriptor: Int32) {
        fd = descriptor
    }

    deinit {
        close()
    }

    public func sendRecord(_ payload: Data, timeoutMilliseconds: Int32 = 10_000) throws {
        let framed = try DroneWireRecordFraming.encodeFrame(payload)
        let descriptor = lock.withLock { fd }
        guard descriptor >= 0 else { throw DroneTransportBackendError.disconnected }
        let rc: Int32 = framed.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return drone_tcp_send_all(descriptor, base, raw.count, timeoutMilliseconds)
        }
        guard rc == 0 else {
            let err = errno
            if err == ETIMEDOUT { throw DroneTransportBackendError.timedOut }
            if err == EPIPE || err == ECONNRESET { throw DroneTransportBackendError.disconnected }
            throw DroneTransportBackendError.ioFailed(err)
        }
    }

    public func receiveRecord(maxBytes: Int = DroneWireRecordFraming.maxFrameBytes, timeoutMilliseconds: Int32 = 10_000) throws -> Data {
        let descriptor = lock.withLock { fd }
        guard descriptor >= 0 else { throw DroneTransportBackendError.disconnected }
        var header = Data(count: DroneWireRecordFraming.headerSize)
        try readExact(from: descriptor, into: &header, timeoutMilliseconds: timeoutMilliseconds)
        let length = try DroneWireRecordFraming.decodeLength(header, maxBytes: maxBytes)
        var payload = Data(count: length)
        try readExact(from: descriptor, into: &payload, timeoutMilliseconds: timeoutMilliseconds)
        return payload
    }

    public func close() {
        let toClose = lock.withLock { () -> Int32 in
            let current = fd
            fd = -1
            return current
        }
        if toClose >= 0 {
            drone_tcp_close(toClose)
        }
    }

    private func readExact(from descriptor: Int32, into buffer: inout Data, timeoutMilliseconds: Int32) throws {
        let count = buffer.count
        let rc: Int32 = buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return drone_tcp_recv_exact(descriptor, base, count, timeoutMilliseconds)
        }
        guard rc == 0 else {
            let err = errno
            if err == ETIMEDOUT { throw DroneTransportBackendError.timedOut }
            if err == ECONNRESET || err == EPIPE { throw DroneTransportBackendError.disconnected }
            throw DroneTransportBackendError.ioFailed(err)
        }
    }
}

public final class DronePOSIXTCPListener: DroneTransportListener, @unchecked Sendable {
    public let port: UInt16
    private let lock = NSLock()
    private var fd: Int32

    public init(host: String = "0.0.0.0", port: UInt16 = 0) throws {
        var bound: UInt16 = 0
        let descriptor = host.withCString { hostPtr in
            drone_tcp_listen(hostPtr, port, &bound)
        }
        guard descriptor >= 0 else {
            throw DroneTransportBackendError.listenFailed(errno)
        }
        fd = descriptor
        self.port = bound
    }

    deinit {
        close()
    }

    public func accept(timeoutMilliseconds: Int32 = 250) throws -> (any DroneTransportConnection)? {
        let descriptor = lock.withLock { fd }
        guard descriptor >= 0 else { throw DroneTransportBackendError.disconnected }
        let client = drone_tcp_accept(descriptor, timeoutMilliseconds)
        if client >= 0 {
            return DronePOSIXTCPConnection(descriptor: client)
        }
        let err = errno
        if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
            return nil
        }
        throw DroneTransportBackendError.disconnected
    }

    public func close() {
        let toClose = lock.withLock { () -> Int32 in
            let current = fd
            fd = -1
            return current
        }
        if toClose >= 0 {
            drone_tcp_close(toClose)
        }
    }
}

public struct DronePOSIXTCPTransportBackend: DroneTransportBackend {
    public init() {}

    public func listen(host: String = "0.0.0.0", port: UInt16 = 0) throws -> any DroneTransportListener {
        try DronePOSIXTCPListener(host: host, port: port)
    }

    public func connect(host: String, port: UInt16, timeoutMilliseconds: Int32 = 5_000) throws -> any DroneTransportConnection {
        let fd = host.withCString { hostPtr in
            drone_tcp_connect(hostPtr, port, timeoutMilliseconds)
        }
        guard fd >= 0 else {
            let err = errno
            if err == ETIMEDOUT { throw DroneTransportBackendError.timedOut }
            throw DroneTransportBackendError.connectFailed(err)
        }
        return DronePOSIXTCPConnection(descriptor: fd)
    }
}
