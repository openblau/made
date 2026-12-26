import Darwin
import Foundation

enum RouteIO {
    static let limit = 1_048_576

    static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: sent), buffer.count - sent)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    static func fields(_ values: [String]) -> Data? {
        var packet = Data()
        for value in values {
            let bytes = Data(value.utf8)
            guard bytes.count <= limit, packet.count + bytes.count + 4 <= limit else { return nil }
            var length = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
            packet.append(bytes)
        }
        return packet
    }

    static func connect(base: URL) -> Int32 {
        var address = sockaddr_un()
        let path = base.appendingPathComponent("route").path
        guard path.utf8.count + 1 <= MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let length = socklen_t(address.sun_len)
        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        var user = uid_t.max, group = gid_t.max
        guard connected == 0, getpeereid(fd, &user, &group) == 0, user == getuid() else { close(fd); return -1 }
        return fd
    }

    static func terminalSize() -> (rows: UInt16, columns: UInt16) {
        var size = winsize()
        guard ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0 else { return (24, 80) }
        return (size.ws_row == 0 ? 24 : size.ws_row, size.ws_col == 0 ? 80 : size.ws_col)
    }
}
