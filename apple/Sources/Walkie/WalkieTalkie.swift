import Foundation

/// Bounded, monotonic-ID outbox for finalized Walkie transcripts captured
/// across transient disconnects (capped at 16 items, 5-minute TTL).
struct WalkieTranscriptOutbox: Codable, Sendable, Equatable {
    static let defaultMaxItems = 16
    static let defaultTTL: TimeInterval = 300
    private static let maxPersistedBytes = 128 * 1_024

    struct Item: Codable, Sendable, Equatable, Identifiable {
        let id: UInt64
        let recordingID: UUID
        let workspaceID: UUID?
        let text: String
        let enqueuedAt: Date
    }

    let maxItems: Int
    let ttl: TimeInterval
    private var nextID: UInt64
    private(set) var items: [Item]

    init(
        maxItems: Int = defaultMaxItems,
        ttl: TimeInterval = defaultTTL,
        nextID: UInt64 = 1,
        items: [Item] = []
    ) {
        self.maxItems = max(1, maxItems)
        self.ttl = max(1, ttl)
        self.nextID = max(1, nextID)
        self.items = Array(items.suffix(self.maxItems))
    }

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }

    @discardableResult
    mutating func enqueue(
        recordingID: UUID,
        workspaceID: UUID?,
        text: String,
        now: Date = Date()
    ) -> UInt64 {
        pruneExpired(now: now)
        if let existing = items.first(where: { $0.recordingID == recordingID }) {
            return existing.id
        }
        let id = nextID
        nextID &+= 1
        if items.count >= maxItems {
            items.removeFirst(items.count - maxItems + 1)
        }
        items.append(Item(
            id: id,
            recordingID: recordingID,
            workspaceID: workspaceID,
            text: text,
            enqueuedAt: now
        ))
        return id
    }

    mutating func pruneExpired(now: Date = Date()) {
        items.removeAll { now.timeIntervalSince($0.enqueuedAt) > ttl }
    }

    mutating func peek(now: Date = Date()) -> Item? {
        pruneExpired(now: now)
        return items.first
    }

    @discardableResult
    mutating func removeFirst() -> Item? {
        guard !items.isEmpty else { return nil }
        return items.removeFirst()
    }

    static func load(from url: URL, now: Date = Date()) -> WalkieTranscriptOutbox {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              size > 0, size <= maxPersistedBytes,
              let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode(WalkieTranscriptOutbox.self, from: data) else {
            return WalkieTranscriptOutbox()
        }
        decoded.pruneExpired(now: now)
        return decoded
    }

    func save(to url: URL) {
        if items.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(self), data.count <= Self.maxPersistedBytes else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Serializes one microphone cycle through final transcription and reliable
/// transport. Enter is deferred until the transcript has been sent, and uses
/// the same recording ID so Pilot can execute in the captured input pane.
@MainActor
@Observable
final class WalkieTalkie {
    enum Phase: Equatable { case idle, preparing, recording, finishing }

    private(set) var phase: Phase = .idle
    private(set) var transcript = ""
    private(set) var statusMessage: String?
    private(set) var rearmToken = 0
    private(set) var pendingOutboxCount = 0

    /// True when a dictation cycle is active or has a finalized, delivered
    /// transcript awaiting Enter so Wingman can route Enter to the pinned pane.
    var hasActiveDictationSession: Bool {
        if phase != .idle { return true }
        guard let recording else { return false }
        return recording.didSend && !recording.didExecute
    }

    static var defaultOutboxURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("walkie-transcript-outbox.json")
    }

    private struct Recording {
        let id = UUID()
        let workspaceID: UUID?
        var didStart = false
        var didAnnounce = false
        var didSend = false
        var didExecute = false
        var wasInterrupted = false
    }

    private struct ExecutionRequest {
        let workspaceID: UUID?
    }

    @ObservationIgnored private let start: @MainActor (Bool) async -> Bool
    @ObservationIgnored private let finish: @MainActor () async -> String
    @ObservationIgnored private let send: @MainActor (SyncMessage) async -> Bool
    @ObservationIgnored private let isConnected: @MainActor () -> Bool
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let outboxStorageURL: URL?
    @ObservationIgnored private var outbox: WalkieTranscriptOutbox
    @ObservationIgnored private var isFlushingOutbox = false
    @ObservationIgnored private var recording: Recording?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var finishTask: Task<Void, Never>?
    @ObservationIgnored private var executionTask: Task<Void, Never>?
    @ObservationIgnored private var pendingExecution: ExecutionRequest?
    @ObservationIgnored private var interruptionGeneration = 0

    init(
        start: @escaping @MainActor (Bool) async -> Bool,
        finish: @escaping @MainActor () async -> String,
        send: @escaping @MainActor (SyncMessage) async -> Bool,
        isConnected: @escaping @MainActor () -> Bool,
        outboxStorageURL: URL? = nil,
        outboxMaxItems: Int = WalkieTranscriptOutbox.defaultMaxItems,
        outboxTTL: TimeInterval = WalkieTranscriptOutbox.defaultTTL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.start = start
        self.finish = finish
        self.send = send
        self.isConnected = isConnected
        self.outboxStorageURL = outboxStorageURL
        self.now = now
        if let outboxStorageURL {
            self.outbox = WalkieTranscriptOutbox.load(from: outboxStorageURL, now: now())
        } else {
            self.outbox = WalkieTranscriptOutbox(maxItems: outboxMaxItems, ttl: outboxTTL)
        }
        self.pendingOutboxCount = outbox.count
    }

    /// Live hypotheses are display-only. Delivery and execution always use the
    /// finalized transcript returned by finish(), including while sending it.
    func displayedTranscript(liveText: String) -> String {
        switch phase {
        case .idle: transcript
        case .preparing: ""
        case .recording: liveText
        case .finishing: recording?.didStart == true ? liveText : ""
        }
    }

    func beginRecording(workspaceID: UUID?, allowRestrictedNetwork: Bool) {
        guard phase == .idle, executionTask == nil else { return }
        let attempt = Recording(workspaceID: workspaceID)
        recording = attempt
        pendingExecution = nil
        guard isConnected() else {
            statusMessage = "Connect to Pilot before recording."
            return
        }
        transcript = ""
        statusMessage = nil
        phase = .preparing
        startTask = Task { [weak self] in
            guard let self else { return }
            let started = await self.start(allowRestrictedNetwork)
            guard self.recording?.id == attempt.id, self.phase == .preparing else { return }
            guard started else {
                self.phase = .idle
                self.rearmToken += 1
                self.statusMessage = "Recording could not start. Hold Volume Down to try again."
                return
            }
            self.recording?.didStart = true
            self.phase = .recording
            let sent = await self.send(.voiceRecord(VoiceRecordCommand(
                control: .start, workspaceID: attempt.workspaceID, recordingID: attempt.id
            )))
            guard self.recording?.id == attempt.id else { return }
            self.recording?.didAnnounce = sent
            if !sent {
                self.statusMessage = "Pilot disconnected. Your transcript will stay on this phone."
            }
        }
    }

    func endRecording() {
        guard phase == .preparing || phase == .recording, let attempt = recording else { return }
        phase = .finishing
        let starting = startTask
        if !attempt.didStart { starting?.cancel() }
        finishTask = Task { [weak self] in
            guard let self else { return }
            // stop() invalidates any startup still waiting on permission; do
            // not wait for that prompt before releasing the microphone.
            let text = await self.finish().trimmingCharacters(in: .whitespacesAndNewlines)
            if attempt.didStart { await starting?.value }
            self.rearmToken += 1
            guard self.recording?.id == attempt.id else { return }
            self.transcript = attempt.didStart ? text : ""
            if self.recording?.didAnnounce == true {
                _ = await self.send(.voiceRecord(VoiceRecordCommand(
                    control: .stop, workspaceID: attempt.workspaceID, recordingID: attempt.id
                )))
            }
            if attempt.didStart, !text.isEmpty {
                let sent: Bool
                if self.recording?.wasInterrupted == false && self.isConnected() {
                    if self.recording?.didAnnounce == false {
                        // Decouple finalized transcript delivery from initial start
                        // jitter: announce now so Pilot pins a target before receiving text.
                        let announced = await self.send(.voiceRecord(VoiceRecordCommand(
                            control: .start, workspaceID: attempt.workspaceID, recordingID: attempt.id
                        )))
                        guard self.recording?.id == attempt.id else { return }
                        self.recording?.didAnnounce = announced
                        if announced {
                            _ = await self.send(.voiceRecord(VoiceRecordCommand(
                                control: .stop, workspaceID: attempt.workspaceID, recordingID: attempt.id
                            )))
                        }
                    }
                    if self.recording?.didAnnounce == true,
                       self.recording?.wasInterrupted == false,
                       self.isConnected() {
                        sent = await self.send(.transcribedSpeech(TranscribedSpeech(
                            workspaceID: attempt.workspaceID, text: text, recordingID: attempt.id
                        )))
                    } else {
                        sent = false
                    }
                } else {
                    sent = false
                }
                self.recording?.didSend = sent
                if sent {
                    self.statusMessage = "Sent to Pilot. Hold Volume Up to execute."
                } else {
                    self.enqueueOutboxTranscript(
                        recordingID: attempt.id,
                        workspaceID: attempt.workspaceID,
                        text: text
                    )
                    self.statusMessage = "Could not send to Pilot. Queued to deliver on reconnect; copy below to keep it."
                }
            } else {
                self.statusMessage = attempt.didStart ? "No speech detected. Hold Volume Down to try again."
                    : "Recording ended before the microphone was ready. Hold Volume Down to try again."
            }
            let pending = self.pendingExecution
            self.pendingExecution = nil
            if let pending, self.recording?.didSend == true {
                if pending.workspaceID == attempt.workspaceID {
                    await self.startExecution(workspaceID: pending.workspaceID).value
                } else {
                    self.statusMessage = "Select the recorded workspace and hold Volume Up to execute."
                }
            }
            self.phase = .idle
            self.startTask = nil
            self.finishTask = nil
        }
    }

    /// Delivers queued finalized transcripts in monotonic order after reconnect.
    /// Returns the number of transcripts reliably handed to the transport.
    @discardableResult
    func flushOutbox() async -> Int {
        guard isConnected(), !isFlushingOutbox else { return 0 }
        isFlushingOutbox = true
        defer {
            isFlushingOutbox = false
            pendingOutboxCount = outbox.count
        }
        var delivered = 0
        while isConnected(), let item = outbox.peek(now: now()) {
            let announced = await send(.voiceRecord(VoiceRecordCommand(
                control: .start,
                workspaceID: item.workspaceID,
                recordingID: item.recordingID
            )))
            guard announced else { break }
            let sent = await send(.transcribedSpeech(TranscribedSpeech(
                workspaceID: item.workspaceID,
                text: item.text,
                recordingID: item.recordingID
            )))
            guard sent else { break }
            _ = outbox.removeFirst()
            persistOutbox()
            delivered += 1
            if recording?.id == item.recordingID {
                recording?.didAnnounce = true
                recording?.didSend = true
                statusMessage = "Sent to Pilot. Hold Volume Up to execute."
            }
        }
        persistOutbox()
        return delivered
    }

    func execute(workspaceID: UUID?) {
        if phase != .idle {
            // One hold means one Enter, even while stop() is still decoding.
            if pendingExecution == nil { pendingExecution = ExecutionRequest(workspaceID: workspaceID) }
            return
        }
        guard executionTask == nil else { return }
        startExecution(workspaceID: workspaceID)
    }

    /// Reliable async execution entry point for Wingman double-pinch so the
    /// Watch receives `"accepted"` only when the reliable transport send succeeds
    /// and active dictation sessions stay pinned to their `recordingID` pane (#552).
    @discardableResult
    func executeReliably(workspaceID: UUID?) async -> Bool {
        let targetWorkspaceID = workspaceID ?? recording?.workspaceID
        if phase == .finishing {
            if pendingExecution == nil {
                pendingExecution = ExecutionRequest(workspaceID: targetWorkspaceID)
            }
            await finishTask?.value
            return recording?.didExecute == true
        }
        if phase != .idle {
            if pendingExecution == nil {
                pendingExecution = ExecutionRequest(workspaceID: targetWorkspaceID)
            }
            return false
        }
        guard executionTask == nil else { return false }
        let generation = interruptionGeneration
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            let sent = await self.performExecution(workspaceID: targetWorkspaceID, generation: generation)
            self.executionTask = nil
            return sent
        }
        executionTask = Task { _ = await task.value }
        return await task.value
    }

    @discardableResult
    private func startExecution(workspaceID: UUID?) -> Task<Void, Never> {
        // Deferred Enter must be cancellable without cancelling finishTask,
        // which keeps the final transcript available after an interruption.
        let generation = interruptionGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            _ = await self.performExecution(workspaceID: workspaceID, generation: generation)
            self.executionTask = nil
        }
        executionTask = task
        return task
    }

    /// Transient peer disconnect while Walkie remains foregrounded cancels any
    /// queued auto-execution without aborting an active hold-to-talk recording;
    /// releasing the button queues the transcript for automatic reconnect delivery.
    func connectionLost() {
        interruptionGeneration += 1
        pendingExecution = nil
        executionTask?.cancel()
        if phase == .recording || phase == .preparing {
            statusMessage = "Pilot disconnected. Your transcript will queue until reconnect."
        }
    }

    /// Backgrounding or explicit interruption stops a hold and never auto-executes it.
    func interrupt() {
        interruptionGeneration += 1
        recording?.wasInterrupted = true
        pendingExecution = nil
        executionTask?.cancel()
        endRecording()
    }

    private func enqueueOutboxTranscript(recordingID: UUID, workspaceID: UUID?, text: String) {
        outbox.enqueue(recordingID: recordingID, workspaceID: workspaceID, text: text, now: now())
        pendingOutboxCount = outbox.count
        persistOutbox()
    }

    private func persistOutbox() {
        guard let outboxStorageURL else { return }
        outbox.save(to: outboxStorageURL)
    }

    /// A model-download prompt is not a recording. Do not let a subsequent Up
    /// hold execute the previous cycle after this attempt could not start.
    func recordingUnavailable(workspaceID: UUID?) {
        guard phase == .idle else { return }
        recording = Recording(workspaceID: workspaceID)
        transcript = ""
    }

    #if DEBUG
    /// Screenshot fixture (`-demoMode YES -demoScenario …` only): puts the HUD
    /// in `phase` without a microphone, model, or peer. Never in release.
    func applyDemoState(phase: Phase, transcript: String = "", statusMessage: String? = nil) {
        recording = Recording(workspaceID: nil, didStart: phase != .preparing)
        self.phase = phase
        self.transcript = transcript
        self.statusMessage = statusMessage
    }
    #endif

    @discardableResult
    private func performExecution(workspaceID: UUID?, generation: Int) async -> Bool {
        guard generation == interruptionGeneration, !Task.isCancelled else { return false }
        guard isConnected() else {
            statusMessage = "Connect to Pilot before sending Enter."
            return false
        }
        if let recording {
            guard recording.workspaceID == workspaceID else {
                statusMessage = "Select the recorded workspace and hold Volume Up to execute."
                return false
            }
            guard recording.didSend, !recording.didExecute else { return false }
            self.recording?.didExecute = true
            let sent = await send(.executeTranscript(ExecuteTranscript(
                recordingID: recording.id, workspaceID: recording.workspaceID
            )))
            if !sent {
                self.recording?.didExecute = false
                statusMessage = "Could not send Enter. Hold Volume Up to try again."
                return false
            }
            statusMessage = "Enter sent to Pilot."
            return true
        } else {
            // Before any dictation, Up can submit an already typed command.
            if let workspaceID {
                guard await send(.selectWorkspace(SelectWorkspace(workspaceID: workspaceID))) else { return false }
            }
            guard generation == interruptionGeneration, !Task.isCancelled, isConnected() else { return false }
            return await send(.terminalInput(.enter))
        }
    }
}

/// Ignore workspace snapshots already in flight when a local volume tap was
/// sent. Once Pilot confirms the selection, its normal updates take over.
struct WalkieWorkspaceSelectionState {
    private var pendingID: UUID?
    private var pendingUntil: Date?

    mutating func select(_ id: UUID, now: Date = Date()) {
        pendingID = id
        pendingUntil = now.addingTimeInterval(2)
    }

    mutating func receive(_ state: WorkspaceState, now: Date = Date()) -> UUID? {
        if let pendingID, let pendingUntil, now < pendingUntil,
           state.workspaces.contains(where: { $0.id == pendingID }),
           state.selectedWorkspaceID != pendingID {
            return pendingID
        }
        pendingID = nil
        pendingUntil = nil
        return state.selectedWorkspaceID
    }
}
