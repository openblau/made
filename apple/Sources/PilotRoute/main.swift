import Darwin
import Foundation

private enum RouteEnd: Error { case exit(Int32), local }

private final class RouteClient {
    let request: RouteInvocation
    let signalFD: Int32
    private var socketFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var token: UUID?
    private var originalTTY: termios?
    private var typing: Bool
    private var known = false
    private var shown: UInt64 = 0
    private var confirmed: UInt64 = 0
    private var pending = Data()
    private var buffer = Data()
    private var warned = false

    init(request: RouteInvocation, signalFD: Int32) {
        self.request = request; self.signalFD = signalFD; token = request.token; typing = request.tty
    }

    deinit {
        restoreTTY()
        if socketFD >= 0 { close(socketFD) }
        if lockFD >= 0 { close(lockFD) }
    }

    private func note(_ text: String) {
        _ = RouteIO.write(Data(("[Pilot] " + text + (originalTTY == nil ? "\n" : "\r\n")).utf8), to: STDERR_FILENO)
    }

    func restoreTTY() {
        if var saved = originalTTY { _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved); originalTTY = nil }
    }

    private func hold(_ id: UUID) -> Bool {
        if lockFD >= 0 { return token == id }
        let path = request.base.appendingPathComponent("commands/" + id.uuidString.lowercased() + ".lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
        token = id; lockFD = fd
        return true
    }

    private func stopIfAway() {
        if socketFD < 0, let token {
            let path = request.base.appendingPathComponent("commands/" + token.uuidString.lowercased() + ".stop").path
            let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 { close(fd) }
        }
    }

    func run() throws -> Never {
        guard let pane = request.pane, request.wantsRemote else { throw RouteEnd.local }
        let paneName = pane.uuidString.lowercased()
        let size = RouteIO.terminalSize()
        if let resumed = request.token {
            guard hold(resumed) else { throw RouteEnd.exit(0) }
            note("Continuing a command that was running on a Drone when this terminal closed.")
        } else {
            socketFD = RouteIO.connect(base: request.base)
            guard socketFD >= 0 else { note("Pilot isn't open, so this ran on this Mac."); throw RouteEnd.local }
            let fields = [
                "4", paneName, FileManager.default.currentDirectoryPath, ProcessInfo.processInfo.environment["PWD"] ?? "",
                request.kind, String(size.rows), String(size.columns), String(size.xpixel), String(size.ypixel),
                request.shell, request.command,
            ]
            guard let header = RouteIO.fields(fields), RouteIO.write(header, to: socketFD) else { throw RouteEnd.exit(1) }
        }
        if request.tty && isatty(STDIN_FILENO) != 0 {
            var mode = termios()
            if tcgetattr(STDIN_FILENO, &mode) == 0 {
                originalTTY = mode; cfmakeraw(&mode)
                guard tcsetattr(STDIN_FILENO, TCSANOW, &mode) == 0 else { throw RouteEnd.exit(1) }
            }
        }
        while true {
            if socketFD < 0 { try rejoin(pane: paneName) }
            var sources = [
                pollfd(fd: signalFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: typing && pending.count < RouteIO.limit ? STDIN_FILENO : -1, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&sources, nfds_t(sources.count), socketFD < 0 ? 500 : -1)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw RouteEnd.exit(1) }
            if sources[0].revents != 0 { try handleSignals() }
            if sources[2].revents != 0 { try readKeys() }
            if sources[1].revents != 0 && socketFD >= 0 { try readResponse() }
        }
    }

    private func rejoin(pane: String) throws {
        guard let token else { note("The connection to Pilot ended before this command finished."); throw RouteEnd.exit(1) }
        let fd = RouteIO.connect(base: request.base)
        if fd >= 0 {
            let fields = ["5", pane, token.uuidString.lowercased(), known ? String(shown) : "", known ? String(confirmed) : ""]
            let wroteHeader = RouteIO.fields(fields).map { RouteIO.write($0, to: fd) } ?? false
            let wrotePending = wroteHeader && RouteIO.writeInputFrames(pending, to: fd)
            let wroteSize = wrotePending && (!request.tty || RouteIO.write(RouteIO.resizeFrame(RouteIO.terminalSize()), to: fd))
            if wroteSize {
                socketFD = fd; warned = false; return
            }
            close(fd)
        }
        if !warned { note("Pilot is closed. This command continues here when Pilot opens. Press Control-C to stop it."); warned = true }
    }

    private func readKeys() throws {
        var bytes = [UInt8](repeating: 0, count: min(16_384, RouteIO.limit - pending.count))
        let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
        if count < 0 && errno == EINTR { return }
        guard count > 0 else { typing = false; return }
        let data = Data(bytes.prefix(count))
        if socketFD < 0 && data.contains(3) { stopIfAway(); throw RouteEnd.exit(130) }
        pending.append(data)
        if socketFD >= 0 && !RouteIO.writeInputFrames(data, to: socketFD) { disconnected() }
    }

    private func handleSignals() throws {
        var signals = [UInt8](repeating: 0, count: 64)
        let count = Darwin.read(signalFD, &signals, signals.count)
        guard count > 0 else { return }
        var sawResize = false
        for signal in signals.prefix(count) {
            switch Int32(signal) {
            case SIGWINCH:
                sawResize = true
            case SIGHUP:
                if !request.tty { stopIfAway() }
                throw RouteEnd.exit(129)
            default:
                stopIfAway(); throw RouteEnd.exit(130)
            }
        }
        if sawResize, request.tty, socketFD >= 0 {
            let frame = RouteIO.resizeFrame(RouteIO.terminalSize())
            if !RouteIO.write(frame, to: socketFD) { disconnected() }
        }
    }

    private func disconnected() {
        if socketFD >= 0 { close(socketFD); socketFD = -1 }
        buffer.removeAll(keepingCapacity: true)
    }

    private func readResponse() throws {
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let n = Darwin.read(socketFD, &bytes, bytes.count)
        if n < 0 && errno == EINTR { return }
        guard n > 0 else { disconnected(); return }
        buffer.append(contentsOf: bytes.prefix(n))
        while buffer.count >= 5 {
            let length = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self))) }
            guard length <= RouteIO.limit else { throw RouteEnd.exit(1) }
            guard buffer.count >= length + 5 else { break }
            let kind = buffer.first!
            let payload = Data(buffer.dropFirst(5).prefix(length))
            buffer.removeFirst(length + 5)
            try frame(kind, payload)
        }
    }

    private func frame(_ kind: UInt8, _ data: Data) throws {
        switch kind {
        case 79, 82:
            guard RouteIO.write(data, to: kind == 79 ? STDOUT_FILENO : STDERR_FILENO) else { throw RouteEnd.exit(141) }
            shown += UInt64(data.count)
        case 78: _ = RouteIO.write(data, to: STDERR_FILENO)
        case 83:
            let fields = String(decoding: data, as: UTF8.self).split(separator: " ")
            guard fields.count == 3, let id = UUID(uuidString: String(fields[0])), let from = UInt64(fields[1]), let to = UInt64(fields[2]),
                  hold(id) else { throw RouteEnd.exit(1) }
            if !known { known = true; shown = from; confirmed = to }
        case 65:
            guard data.count == 8 else { throw RouteEnd.exit(1) }
            let to = data.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
            if to > confirmed { pending.removeFirst(Int(min(to - confirmed, UInt64(pending.count)))); confirmed = to }
        case 76:
            if !data.isEmpty { note(String(decoding: data, as: UTF8.self)) }
            throw RouteEnd.local
        case 88:
            guard let code = data.first else { throw RouteEnd.exit(1) }
            if data.count > 1, let path = request.cwdRecord {
                let fd = open(path, O_WRONLY | O_TRUNC | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
                if fd >= 0 { _ = RouteIO.write(Data(data.dropFirst()), to: fd); close(fd) }
            }
            throw RouteEnd.exit(Int32(code))
        default: throw RouteEnd.exit(1)
        }
    }
}

private func route() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.first == "--classify", args.count == 2 { return ShellTokenizer.requiresMac(args[1]) ? 0 : 1 }
    var prompt: String?
    if args.first == "--agent" {
        var input = Data()
        while input.count <= 65_536 {
            let chunk = FileHandle.standardInput.readData(ofLength: min(8192, 65_537 - input.count))
            if chunk.isEmpty { break }
            input.append(chunk)
        }
        guard input.count <= 65_536, let value = String(data: input, encoding: .utf8), !value.isEmpty else { return 1 }
        prompt = value
    }
    let request = RouteInvocation(arguments: args, environment: ProcessInfo.processInfo.environment, executable: CommandLine.arguments[0], agentPrompt: prompt)
    if args.drop(while: { $0 == "--tty" }).first == "--resume" && !request.wantsRemote { return 0 }
    if !request.wantsRemote { return request.runLocally() }
    let fd = route_signal_reader()
    guard fd >= 0 else { return 1 }
    defer { close(fd) }
    _ = signal(SIGPIPE, SIG_IGN)
    let client = RouteClient(request: request, signalFD: fd)
    do { try client.run() } catch RouteEnd.local {
        client.restoreTTY(); _ = signal(SIGPIPE, SIG_DFL)
        return request.runLocally()
    } catch RouteEnd.exit(let status) { return status } catch { return 1 }
}

exit(route())
