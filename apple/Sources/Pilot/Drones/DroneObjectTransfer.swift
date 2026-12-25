import Foundation

/// How much of a project has reached a Drone.
struct DroneCopyProgress: Equatable, Sendable {
    var sent = 0
    var total: Int
    var started = ContinuousClock.now

    /// 100 is left for the moment the files are in place.
    var percent: Int { total > 0 ? min(99, sent * 100 / total) : 99 }

    /// Bytes a second, once there is enough to go by.
    func speed(at now: ContinuousClock.Instant = .now) -> Double? {
        let seconds = (now - started) / .seconds(1)
        return seconds >= 1 && sent > 0 ? Double(sent) / seconds : nil
    }

    func summary(at now: ContinuousClock.Instant = .now) -> String {
        func size(_ bytes: Double) -> String { bytes >= 1e9 ? String(format: "%.1f GB", bytes / 1e9) : String(format: "%.0f MB", bytes / 1e6) }
        var text = "\(percent)% of \(size(Double(total)))"
        guard let speed = speed(at: now) else { return text }
        text += ", \(size(speed))/s"
        let left = Double(max(0, total - sent)) / speed
        if left >= 90 { text += ", about \(Int((left / 60).rounded(.up))) min left" } else if left >= 1 { text += ", about \(Int(left.rounded(.up))) s left" }
        return text
    }
}

/// Sends a project's Git objects to its copy on a Drone.
///
/// Like rsync, it sends only what the other side does not have. Unlike rsync,
/// it does not work through files one after another: objects go in batches,
/// several at the same time. Each batch is stored on the Drone as soon as it
/// is complete, so an interrupted copy continues with the next batch.
///
/// Looking for deltas between large files costs far more time than a local
/// network needs to carry them, so Git is told not to, and files that do not
/// compress are sent as they are.
struct DroneObjectTransfer: Sendable {
    struct Object: Equatable, Sendable {
        var id: String
        var isBlob: Bool
        /// The size of the content, and of what Git stored for it here.
        var bytes: Int
        var storedBytes: Int
    }

    struct Batch: Equatable, Sendable {
        var ids: [String] = []
        var isCompressed: Bool
        /// About how much is sent for it.
        var bytes = 0
    }

    typealias Report = @Sendable (DroneCopyProgress) -> Void

    /// What a lane has to send again after an interruption, at most.
    static let batchBytes = 8 * 1_048_576
    private static let batchObjects = 10_000
    /// Small batches become loose objects, so many small edits do not leave
    /// as many packs behind.
    private static let looseObjects = 100
    private static let stallLimit: Duration = .seconds(90)
    private static let attempts = 8

    var root: URL
    var folder: String
    var environment: [String: String]
    var shell: DroneShell
    /// Waits before a retry; tests replace it.
    var pause: @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .seconds(min(1 << $0, 15))) }

    static func batches(_ objects: [Object]) -> [Batch] {
        var finished: [Batch] = []
        var open: [Batch] = [Batch(isCompressed: true), Batch(isCompressed: false)]
        // Commits and folders first, then the largest files, so that one large
        // file at the end does not keep a single lane busy alone.
        for object in objects.sorted(by: { ($0.isBlob ? 1 : 0, -$0.bytes, $0.id) < ($1.isBlob ? 1 : 0, -$1.bytes, $1.id) }) {
            let compresses = !object.isBlob || object.storedBytes * 10 < object.bytes * 9
            let index = compresses ? 0 : 1
            open[index].ids.append(object.id)
            open[index].bytes += (compresses ? object.storedBytes : object.bytes) + 32
            if open[index].bytes >= batchBytes || open[index].ids.count >= batchObjects {
                finished.append(open[index])
                open[index] = Batch(isCompressed: compresses)
            }
        }
        return finished + open.filter { !$0.ids.isEmpty }
    }

    func send(_ batches: [Batch], report: @escaping Report) async throws {
        let counter = Counter(total: batches.reduce(0) { $0 + $1.bytes }, report: report)
        // An older Drone answers each small piece before the next one, so more
        // lanes make up for it. A newer one needs only enough to share the CPU work.
        let lanes = await shell.endpoint()?.takesPipeInputAhead == true ? 5 : 10
        try await withThrowingTaskGroup(of: Void.self) { group in
            var waiting = batches.makeIterator()
            for _ in 0 ..< lanes {
                guard let batch = waiting.next() else { break }
                group.addTask { try await send(batch, counter) }
            }
            while try await group.next() != nil {
                if let batch = waiting.next() { group.addTask { try await send(batch, counter) } }
            }
        }
    }

    private func send(_ batch: Batch, _ counter: Counter) async throws {
        for attempt in 0... {
            var counted = 0
            do {
                return try await sendOnce(batch) { bytes in
                    let step = min(bytes, batch.bytes - counted)
                    counted += step
                    counter.add(step)
                }
            } catch {
                counter.add(-counted)
                if error is CancellationError || Task.isCancelled || attempt + 1 >= Self.attempts || Self.isFinal(error) { throw error }
                try await pause(attempt)
            }
        }
    }

    private static func isFinal(_ error: any Error) -> Bool {
        switch error {
        case DroneRemoteTerminalError.remote("unauthorized"), DroneRemoteTerminalError.remote(DroneWireErrorCode.droneDraining),
             DroneProjectSync.Failure.git: true
        default: false
        }
    }

    private func sendOnce(_ batch: Batch, sent: @escaping (Int) -> Void) async throws {
        let pack = try GitPack(batch, root: root, environment: environment)
        defer { pack.stop() }
        let isLoose = batch.ids.count < Self.looseObjects && batch.bytes < Self.batchBytes / 4
        let pipe = try await DronePipe.open(DroneProjectSync.Script.receive(folder: folder, isLoose: isLoose), endpoint: shell.endpoint)
        nonisolated(unsafe) let sent = sent
        try await pipe.finish(stallingAfter: Self.stallLimit) {
            var counted: UInt64 = 0
            func count() async {
                let accepted = await pipe.acceptedInput
                sent(Int(accepted - counted))
                counted = accepted
            }
            while let data = await pack.read(await pipe.pieceBytes) {
                try await pipe.write(data)
                await count()
            }
            guard await pack.succeeded() else { throw DroneProjectSync.Failure.git("Git couldn't read all of the project's files.") }
            try await pipe.flush()
            var answer = Data()
            while let data = try await pipe.read() {
                answer.append(data)
                guard answer.count < 4_096 else { throw DronePipe.Failure.tooMuchOutput }
            }
            guard String(decoding: answer, as: UTF8.self).hasSuffix("ok\n") else {
                throw DroneProjectSync.Failure.copyFailed("Part of the project did not arrive.")
            }
            sent(batch.bytes)
        }
    }

    /// Adds up what every lane has sent.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private let report: Report
        private var progress: DroneCopyProgress

        init(total: Int, report: @escaping Report) {
            progress = DroneCopyProgress(total: total)
            self.report = report
            report(progress)
        }

        func add(_ bytes: Int) {
            guard bytes != 0 else { return }
            lock.withLock {
                progress.sent += bytes
                report(progress)
            }
        }
    }
}

/// `git pack-objects` for one batch, read in large pieces.
private final class GitPack: @unchecked Sendable {
    private let process = Process()
    private let output = Pipe()
    private let queue = DispatchQueue(label: "app.blau.pilot.drone-pack")
    private let list: URL
    /// Left once Git has ended; `waitUntilExit` can miss that on a queue.
    private let running = DispatchGroup()

    init(_ batch: DroneObjectTransfer.Batch, root: URL, environment: [String: String]) throws {
        list = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-drone-\(UUID().uuidString).objects")
        try Data((batch.ids.joined(separator: "\n") + "\n").utf8).write(to: list)
        defer { try? FileManager.default.removeItem(at: list) }
        process.executableURL = DroneProjectSync.gitURL
        process.arguments = DroneProjectSync.options + [
            "-c", "pack.compression=\(batch.isCompressed ? 1 : 0)", "-c", "pack.threads=1",
            "pack-objects", "--stdout", "--window=0", "-q",
        ]
        process.currentDirectoryURL = root
        process.environment = DroneProjectSync.gitEnvironment(environment)
        process.standardInput = try FileHandle(forReadingFrom: list)
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .userInitiated
        running.enter()
        process.terminationHandler = { [running] _ in running.leave() }
        do { try process.run() } catch {
            running.leave()
            throw error
        }
    }

    /// The next `count` bytes; fewer only at the end, and nil after it.
    func read(_ count: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let descriptor = output.fileHandleForReading.fileDescriptor
                var buffer = Data(count: count)
                let filled = buffer.withUnsafeMutableBytes { raw in
                    var filled = 0
                    while filled < count {
                        let read = Darwin.read(descriptor, raw.baseAddress! + filled, count - filled)
                        if read < 0, errno == EINTR { continue }
                        guard read > 0 else { break }
                        filled += read
                    }
                    return filled
                }
                continuation.resume(returning: filled == 0 ? nil : filled == count ? buffer : Data(buffer.prefix(filled)))
            }
        }
    }

    func succeeded() async -> Bool {
        await withCheckedContinuation { continuation in
            running.notify(queue: queue) { [self] in
                continuation.resume(returning: process.terminationReason == .exit && process.terminationStatus == 0)
            }
        }
    }

    func stop() { if process.isRunning { process.terminate() } }
}
