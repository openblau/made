import DronePOSIX
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import Testing

@Suite("POSIX Socket Tuning, Buffered Recv, Scatter-Gather Writev & Poll (#562)")
struct POSIXSocketPerfTests {

    @Test("TCP sockets configure 15s/5s/3 keepalive timeouts (30s dead-peer detection) on both client and server")
    func tcpKeepaliveTuning() throws {
        var boundPort: UInt16 = 0
        let listenFD = "127.0.0.1".withCString { drone_tcp_listen($0, 0, &boundPort) }
        try #require(listenFD >= 0 && boundPort > 0)
        defer { drone_tcp_close(listenFD) }

        let clientFD = "127.0.0.1".withCString { drone_tcp_connect($0, boundPort, 3_000) }
        try #require(clientFD >= 0)
        defer { drone_tcp_close(clientFD) }

        let serverFD = drone_tcp_accept_nonblock(listenFD)
        try #require(serverFD >= 0)
        defer { drone_tcp_close(serverFD) }

        for fd in [clientFD, serverFD] {
            var idle: Int32 = -1
            var intvl: Int32 = -1
            var cnt: Int32 = -1
            #expect(drone_tcp_get_keepalive(fd, &idle, &intvl, &cnt) == 0)
            #expect(idle == 15)
            #expect(intvl == 5)
            #expect(cnt == 3)

            // Also verify SO_KEEPALIVE and TCP_NODELAY directly via getsockopt
            var keepalive: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            #expect(getsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keepalive, &len) == 0)
            #expect(keepalive != 0)

            var nodelay: Int32 = 0
            len = socklen_t(MemoryLayout<Int32>.size)
            #expect(getsockopt(fd, Int32(IPPROTO_TCP), Int32(TCP_NODELAY), &nodelay, &len) == 0)
            #expect(nodelay != 0)
        }
    }

    @Test("drone_tcp_send_vectored scatters [4B len + header + 64 KiB payload] and drone_tcp_recv_some reads in buffered chunks")
    func vectoredSendAndBufferedRecv() throws {
        var boundPort: UInt16 = 0
        let listenFD = "127.0.0.1".withCString { drone_tcp_listen($0, 0, &boundPort) }
        try #require(listenFD >= 0)
        defer { drone_tcp_close(listenFD) }

        let clientFD = "127.0.0.1".withCString { drone_tcp_connect($0, boundPort, 3_000) }
        try #require(clientFD >= 0)
        defer { drone_tcp_close(clientFD) }

        let serverFD = drone_tcp_accept_nonblock(listenFD)
        try #require(serverFD >= 0)
        defer { drone_tcp_close(serverFD) }

        // Empty non-blocking recv_some immediately returns -1 with EAGAIN/EWOULDBLOCK
        var probe = [UInt8](repeating: 0, count: 64)
        let emptyRead = probe.withUnsafeMutableBytes { drone_tcp_recv_some(serverFD, $0.baseAddress, $0.count) }
        #expect(emptyRead == -1)
        #expect(errno == EAGAIN || errno == EWOULDBLOCK)

        // Scatter-gather send [4B length + 10B AEAD header + 64 KiB payload] in one vectored call!
        let header = Data([0x02, 0x02, 0, 0, 0, 0, 0, 0, 0, 7])
        let payload = Data((0 ..< 65_536).map { UInt8(($0 &* 31) & 0xFF) })
        var lenBE = UInt32(header.count + payload.count).bigEndian
        let rc: Int32 = withUnsafeBytes(of: &lenBE) { lenRaw in
            header.withUnsafeBytes { hdrRaw in
                payload.withUnsafeBytes { payRaw in
                    let iovs = [
                        drone_iovec(base: lenRaw.baseAddress, len: 4),
                        drone_iovec(base: hdrRaw.baseAddress, len: hdrRaw.count),
                        drone_iovec(base: payRaw.baseAddress, len: payRaw.count),
                    ]
                    return iovs.withUnsafeBufferPointer { buf in
                        drone_tcp_send_vectored_all(clientFD, buf.baseAddress, buf.count, 5_000)
                    }
                }
            }
        }
        #expect(rc == 0)

        let expectedTotal = 4 + header.count + payload.count
        var received = Data()
        received.reserveCapacity(expectedTotal)
        var scratch = [UInt8](repeating: 0, count: Int(DRONE_TCP_RECV_MAX_CHUNK))
        let deadline = ContinuousClock.now + .seconds(3)
        while received.count < expectedTotal, ContinuousClock.now < deadline {
            var entry = drone_poll_entry(fd: serverFD, events: UInt16(DRONE_POLL_IN), revents: 0)
            let ready = drone_poll_wait(&entry, 1, 500)
            #expect(ready >= 0)
            guard ready > 0 else { continue }
            let n = scratch.withUnsafeMutableBytes { drone_tcp_recv_some(serverFD, $0.baseAddress, $0.count) }
            if n > 0 {
                received.append(contentsOf: scratch.prefix(n))
            }
        }
        #expect(received.count == expectedTotal)
        var expected = Data()
        withUnsafeBytes(of: &lenBE) { expected.append(contentsOf: $0) }
        expected.append(header)
        expected.append(payload)
        #expect(received == expected)
    }

    @Test("drone_poll_wait and wakeup pipe signal/drain wake immediately")
    func pollWaitAndWakeupPipe() throws {
        var rfd: Int32 = -1
        var wfd: Int32 = -1
        #expect(drone_wakeup_pipe_open(&rfd, &wfd) == 0)
        defer {
            _ = close(rfd)
            _ = close(wfd)
        }

        // No signal -> timeout 15 ms returns 0
        var entry = drone_poll_entry(fd: rfd, events: UInt16(DRONE_POLL_IN), revents: 0)
        #expect(drone_poll_wait(&entry, 1, 15) == 0)

        // Signal wakeup pipe -> returns immediately with DRONE_POLL_IN
        drone_wakeup_pipe_signal(wfd)
        let started = ContinuousClock.now
        let ready = drone_poll_wait(&entry, 1, 2_000)
        let elapsed = started.duration(to: .now)
        #expect(ready == 1)
        #expect((entry.revents & UInt16(DRONE_POLL_IN)) != 0)
        #expect(elapsed < .milliseconds(500))

        // Drain clears readiness
        drone_wakeup_pipe_drain(rfd)
        #expect(drone_poll_wait(&entry, 1, 10) == 0)
    }
}
