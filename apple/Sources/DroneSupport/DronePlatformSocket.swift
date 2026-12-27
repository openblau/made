import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
#if canImport(DronePOSIX)
import DronePOSIX
#endif

/// Narrow OS adapter abstracting local Unix domain control sockets between
/// Darwin (`getpeereid`, `SO_NOSIGPIPE`, `sun_len`) and Linux
/// (`SO_PEERCRED`, `MSG_NOSIGNAL`, `accept4(SOCK_CLOEXEC|SOCK_NONBLOCK)`).
public enum DronePlatformSocket {
    public static let maxSunPathBytes = 104

    public static func validatePath(_ url: URL) throws {
        let bytes = url.path.utf8
        guard !bytes.isEmpty, bytes.count < maxSunPathBytes, !bytes.contains(0) else {
            throw DroneWorkerError.unsafeFile
        }
    }

    public static func verifySocketMetadata(at url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFSOCK,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0
        else {
            throw DroneWorkerError.unsafeFile
        }
    }

    public static func verifyPeerSameUID(_ fd: Int32) -> Bool {
        #if canImport(DronePOSIX)
        return drone_verify_socket_peer(fd) == 0
        #elseif !os(Linux)
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
        #else
        return false
        #endif
    }

    public static func sendNoSigpipe(_ fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Int {
        #if canImport(DronePOSIX)
        return Int(drone_socket_send(fd, bytes, count))
        #elseif !os(Linux)
        return send(fd, bytes, count, MSG_DONTWAIT)
        #else
        return -1
        #endif
    }

    public static func connectControl(at url: URL) throws -> Int32 {
        try validatePath(url)
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(url.deletingLastPathComponent()) else {
            throw DroneWorkerError.unsafeFile
        }
        try verifySocketMetadata(at: url)
        #if canImport(DronePOSIX)
        let fd = drone_connect_control(url.path)
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        return fd
        #elseif !os(Linux)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigpipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            dest.copyBytes(from: Array(url.path.utf8) + [0])
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0, verifyPeerSameUID(fd) else {
            _ = close(fd)
            throw DroneWorkerError.operationFailed
        }
        return fd
        #else
        throw DroneWorkerError.operationFailed
        #endif
    }

    public static func listenControl(at url: URL) throws -> Int32 {
        try validatePath(url)
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFSOCK else {
                throw DroneWorkerError.unsafeFile
            }
            #if canImport(DronePOSIX)
            let probe = drone_connect_control(url.path)
            if probe >= 0 {
                _ = close(probe)
                throw DroneWorkerError.operationFailed
            }
            guard errno == ECONNREFUSED, unlink(url.path) == 0 else {
                throw DroneWorkerError.operationFailed
            }
            #else
            guard unlink(url.path) == 0 else { throw DroneWorkerError.operationFailed }
            #endif
        } else if errno != ENOENT {
            throw DroneWorkerError.unsafeFile
        }
        #if canImport(DronePOSIX)
        let fd = drone_listen_control(url.path)
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        return fd
        #else
        throw DroneWorkerError.operationFailed
        #endif
    }

    public static func acceptControl(from listener: Int32) -> Int32 {
        #if canImport(DronePOSIX)
        return drone_accept_control(listener)
        #elseif !os(Linux)
        let peer = accept(listener, nil, nil)
        guard peer >= 0 else { return -1 }
        _ = fcntl(peer, F_SETFD, FD_CLOEXEC)
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        var noSigpipe: Int32 = 1
        _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        guard verifyPeerSameUID(peer) else {
            _ = close(peer)
            errno = EPERM
            return -1
        }
        return peer
        #else
        return -1
        #endif
    }
}
