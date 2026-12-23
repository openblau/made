import AVFoundation
import AudioToolbox
import CoreImage
import CoreMediaIO
import Foundation

struct IOSCaptureDevice: Identifiable, Sendable, Equatable {
    enum Readiness: Sendable, Equatable {
        /// Published in CoreMediaIO and ready to stream immediately.
        case ready
        /// Physically connected on USB; unlock and tap Trust on the device.
        case needsTrust
        /// Physically connected and paired on USB; screen capture not yet published in CMIO.
        case usbOnly
        /// CoreMediaIO reports dead/streaming error; targeted USB re-enumeration can heal it.
        case wedged
    }

    /// Stable canonical identifier: hardware UDID when known, else CoreMediaIO uniqueID.
    let id: String
    let name: String
    let modelID: String
    /// Hardware UDID (`00008150-0011055E0240401C`) from IOKit/MobileDevice when known.
    let udid: String?
    /// Raw IOKit USB serial number (no hyphens), used for targeted per-device USB re-enumeration.
    let usbSerial: String?
    /// CoreMediaIO `AVCaptureDevice.uniqueID` when published by `iOSScreenCaptureAssistant`.
    let cmioUniqueID: String?
    /// Live CoreMediaIO `CMIOObjectID` when published.
    let cmioObjectID: UInt32?
    let readiness: Readiness

    init(
        id: String,
        name: String,
        modelID: String,
        udid: String? = nil,
        usbSerial: String? = nil,
        cmioUniqueID: String? = nil,
        cmioObjectID: UInt32? = nil,
        readiness: Readiness = .ready
    ) {
        self.id = id
        self.name = name
        self.modelID = modelID
        self.udid = udid
        self.usbSerial = usbSerial
        self.cmioUniqueID = cmioUniqueID ?? (udid == nil ? id : nil)
        self.cmioObjectID = cmioObjectID
        self.readiness = readiness
    }

    var detail: String? {
        switch readiness {
        case .needsTrust:
            return "Unlock & tap Trust on device"
        case .usbOnly:
            return "Connected over USB · Waking capture"
        case .wedged:
            return "Reconnecting USB capture"
        case .ready:
            let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedModel.isEmpty,
                  trimmedModel.localizedCaseInsensitiveCompare(name) != .orderedSame else { return nil }
            return trimmedModel
        }
    }
}

/// CoreMedia identifies tethered screens by their muxed recording format.
/// Some sources only publish video or lack format metadata during discovery,
/// so keep the name/model and Apple USB checks as fallbacks.
enum IOSCaptureDiscoveryPolicy {
    /// `kIOAudioDeviceTransportTypeUSB` (`'usb '`). `AVCaptureDevice` exposes
    /// the value but AVFoundation does not provide a Swift-native enum for it.
    private static let usbTransportType = Int32(bitPattern: 0x7573_6220)

    static func includes(
        name: String,
        modelID: String,
        manufacturer: String,
        isMuxed: Bool,
        transportType: Int32,
        formats: [CMFormatDescription] = []
    ) -> Bool {
        // A USB-C iPhone can report 'othr' transport and a user-chosen name.
        if formats.contains(where: {
            CMFormatDescriptionGetMediaType($0) == kCMMediaType_Muxed
                && CMFormatDescriptionGetMediaSubType($0) == kCMMuxedStreamType_EmbeddedDeviceScreenRecording
        }) { return true }

        let identity = "\(name) \(modelID)"
        let identityWords = identity.components(separatedBy: CharacterSet.alphanumerics.inverted)
        let hasIOSIdentity = identity.localizedCaseInsensitiveContains("iphone")
            || identity.localizedCaseInsensitiveContains("ipad")
            || identityWords.contains {
                $0.localizedCaseInsensitiveCompare("ios") == .orderedSame
            }
        if hasIOSIdentity { return true }

        let normalizedManufacturer = manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
        return isMuxed
            && normalizedManufacturer.localizedCaseInsensitiveCompare("Apple Inc.") == .orderedSame
            && transportType == usbTransportType
    }
}

enum IOSCaptureAudioPairingPolicy {
    /// AVFoundation exposes no public relationship between separate video and
    /// audio capture devices. Only identical unique IDs are authoritative;
    /// names and model IDs are not unique when two phones are connected.
    static func matches(videoUniqueID: String, audioUniqueID: String) -> Bool {
        videoUniqueID == audioUniqueID
    }
}

/// Point-in-time CoreMediaIO DAL health snapshot for a tethered iOS device.
struct CMIODeviceSnapshot: Sendable, Equatable {
    let objectID: UInt32
    let uniqueID: String
    let isAlive: Bool
    let hasStreamingError: Bool
}

/// Queries CoreMediaIO DAL state directly so Pilot can detect stale/zombie
/// `iOSScreenCaptureAssistant` devices (where the daemon keeps advertising an
/// `AVCaptureDALDevice` whose cached `IOUSBDeviceInterface` went invalid and
/// throws `kCMIOHardwareBadDeviceError` / `'!dev'` on every `StartStream`).
enum CMIOScreenCaptureProbe {
    static let badDeviceError: OSStatus = OSStatus(kCMIOHardwareBadDeviceError)

    static func snapshot(forUniqueID uniqueID: String) -> CMIODeviceSnapshot? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else { return nil }

        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.stride
        guard count > 0 else { return nil }
        var deviceIDs = [CMIOObjectID](repeating: 0, count: count)
        var dataUsed: UInt32 = 0
        guard CMIOObjectGetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            dataSize,
            &dataUsed,
            &deviceIDs
        ) == noErr else { return nil }

        let returnedCount = Int(dataUsed) / MemoryLayout<CMIOObjectID>.stride
        for deviceID in deviceIDs.prefix(returnedCount) {
            guard let uid = deviceUID(for: deviceID), uid == uniqueID else { continue }
            let alive = uint32Property(
                deviceID: deviceID,
                selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsAlive)
            ).map { $0 != 0 } ?? true
            let streamingError = uint32Property(
                deviceID: deviceID,
                selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceHasStreamingError)
            ).map { $0 != 0 } ?? false
            return CMIODeviceSnapshot(
                objectID: deviceID,
                uniqueID: uid,
                isAlive: alive,
                hasStreamingError: streamingError
            )
        }
        return nil
    }

    static func underlyingOSStatus(from error: NSError?) -> OSStatus? {
        var current = error
        var depth = 0
        while let err = current, depth < 8 {
            if err.domain == NSOSStatusErrorDomain || err.code == Int(badDeviceError) {
                return OSStatus(err.code)
            }
            if let statusNumber = err.userInfo[AVErrorDeviceKey] as? NSNumber,
               statusNumber.int32Value == badDeviceError {
                return badDeviceError
            }
            current = err.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return nil
    }

    static func isStaleUSBAssistantError(_ error: NSError?) -> Bool {
        underlyingOSStatus(from: error) == badDeviceError
    }

    static func describeError(_ error: NSError?) -> String {
        guard let error else { return "unknown error" }
        var parts = ["\(error.domain) (\(error.code)): \(error.localizedDescription)"]
        if let status = underlyingOSStatus(from: error) {
            parts.append("OSStatus=\(fourCCString(status))")
        }
        return parts.joined(separator: " ")
    }

    static func fourCCString(_ status: OSStatus) -> String {
        let value = UInt32(bitPattern: status)
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
           let fourCC = String(bytes: bytes, encoding: .ascii) {
            return "'\(fourCC)' (\(status))"
        }
        return "\(status)"
    }

    private static func deviceUID(for deviceID: CMIOObjectID) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var rawUID: Unmanaged<CFString>?
        var dataUsed: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &rawUID) { pointer in
            CMIOObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<Unmanaged<CFString>?>.size),
                &dataUsed,
                pointer
            )
        }
        guard status == noErr else { return nil }
        return rawUID?.takeRetainedValue() as String?
    }

    private static func uint32Property(deviceID: CMIOObjectID, selector: CMIOObjectPropertySelector) -> UInt32? {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(deviceID, &address) else { return nil }
        var value: UInt32 = 0
        var dataUsed: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &dataUsed,
            &value
        )
        return status == noErr ? value : nil
    }
}

/// Prevents the `.failed`-state background rescan from thrashing against an
/// unchanged zombie CMIO device advertised by a wedged `iOSScreenCaptureAssistant`.
///
/// Once capture fails for a given CMIO device instance, passive polling waits
/// until one of the following real recovery signals occurs:
/// 1. The device disappears and later reappears (`sawAbsenceSinceFailure`), OR
/// 2. CoreMediaIO assigns a different `CMIOObjectID` (the daemon restarted or
///    re-enumerated the USB interface cleanly), AND the device is alive without
///    a streaming error.
///
/// Explicit user actions (`Retry`, `Restart Capture Service…`, or selecting a
/// device) clear the gate immediately.
struct IOSCaptureStaleDeviceGate: Sendable, Equatable {
    enum RescanDecision: Sendable, Equatable {
        case wait
        case reconnect
    }

    let uniqueID: String
    let failedCMIOObjectID: UInt32?
    private(set) var sawAbsenceSinceFailure: Bool

    init(uniqueID: String, failedCMIOObjectID: UInt32?, sawAbsenceSinceFailure: Bool = false) {
        self.uniqueID = uniqueID
        self.failedCMIOObjectID = failedCMIOObjectID
        self.sawAbsenceSinceFailure = sawAbsenceSinceFailure
    }

    mutating func markDeviceDisconnected() {
        sawAbsenceSinceFailure = true
    }

    mutating func evaluateRescan(
        devicePresent: Bool,
        cmioSnapshot: CMIODeviceSnapshot?
    ) -> RescanDecision {
        guard devicePresent else {
            sawAbsenceSinceFailure = true
            return .wait
        }
        if let cmioSnapshot, !cmioSnapshot.isAlive || cmioSnapshot.hasStreamingError {
            return .wait
        }
        if sawAbsenceSinceFailure {
            return .reconnect
        }
        if let failedCMIOObjectID,
           let currentID = cmioSnapshot?.objectID,
           currentID != failedCMIOObjectID {
            return .reconnect
        }
        return .wait
    }
}

// MARK: - Capture coordinator

/// Receives video + audio sample buffers off the capture queue and does two
/// jobs: hand back a single frame for screenshots, and write recordings to
/// disk with `AVAssetWriter`. Writing the buffers ourselves (rather than via
/// `AVCaptureMovieFileOutput`) is what keeps the recording at the device's
/// native dimensions: the writer is sized from the first video frame's real
/// `CMVideoFormatDescription`, so the file is exactly what the session
/// delivers — the same frames the preview shows (issue #56).
///
/// All mutable state is guarded by `lock`. The two data outputs share one
/// serial delivery queue, so video/audio callbacks never overlap; only
/// `start`/`stopRecording` (called from the main actor) race them, and the
/// lock serializes that.
final class CaptureCoordinator: NSObject,
    AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate,
    @unchecked Sendable {
    private let lock = NSLock()
    private let ciContext = CIContext()
    private var pending: [UUID: CheckedContinuation<CGImage, Error>] = [:]
    /// Newest video frame (one pooled buffer held) so a screen drag starts synchronously.
    private var latestImageBuffer: CVImageBuffer?

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var recordingURL: URL?
    private var armed = false      // start requested; writer is built on the first frame
    private var finishing = false

    /// Called on completion with the saved URL and an error description (if any).
    var onFinish: (@Sendable (URL, String?) -> Void)?

    deinit {
        shutdown()
    }

    func shutdown() {
        lock.withLock { latestImageBuffer = nil }
        cancelPendingFrames(reason: .coordinatorReleased)
        stopRecording(reason: "Recording stopped because the capture coordinator closed.")
    }

    // MARK: Screenshot

    func nextFrame(timeout: TimeInterval = 2) async throws -> CGImage {
        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                pending[requestID] = continuation
                lock.unlock()

                if Task.isCancelled {
                    resolveFrameRequest(requestID, result: .failure(CaptureFrameError.cancelled))
                    return
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.resolveFrameRequest(requestID, result: .failure(CaptureFrameError.timedOut))
                }
            }
        } onCancel: { [weak self] in
            self?.resolveFrameRequest(requestID, result: .failure(CaptureFrameError.cancelled))
        }
    }

    private func cgImage(from imageBuffer: CVImageBuffer) -> CGImage? {
        let ciImage = CIImage(cvImageBuffer: imageBuffer)
        return ciContext.createCGImage(ciImage, from: ciImage.extent)
    }

    func latestFrame() -> CGImage? {
        lock.withLock { latestImageBuffer }.flatMap(cgImage(from:))
    }

    func cancelPendingFrames(reason: CaptureFrameError) {
        let continuations = lock.withLock {
            let list = Array(pending.values)
            pending.removeAll()
            return list
        }
        continuations.forEach { $0.resume(throwing: reason) }
    }

    private func resolveFrameRequest(_ id: UUID, result: Result<CGImage, Error>) {
        lock.withLock { pending.removeValue(forKey: id) }?.resume(with: result)
    }

    // MARK: Recording control

    @discardableResult
    func startRecording(to url: URL) -> Bool {
        lock.withLock {
            guard writer == nil, !armed, !finishing else { return false }
            recordingURL = url
            armed = true
            finishing = false
            return true
        }
    }

    func stopRecording(reason: String? = nil) {
        lock.lock()
        if finishing {
            lock.unlock()
            return
        }
        guard let writer else {
            // An armed/no-frame recording still has to finish the public state
            // machine; otherwise DeviceCaptureSession stays "recording" forever.
            let wasArmed = armed
            let url = recordingURL
            let callback = onFinish
            armed = false
            recordingURL = nil
            lock.unlock()
            if wasArmed, let url {
                callback?(url, reason ?? "Recording stopped before the first video frame arrived.")
            }
            return
        }
        finishing = true
        let url = recordingURL ?? writer.outputURL
        let callback = onFinish
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        lock.unlock()

        writer.finishWriting { [weak self] in
            self?.recordingWriterDidFinish(url: url, callback: callback)
        }
    }

    /// `AVAssetWriter` is explicitly non-Sendable. Keep it behind this
    /// coordinator's lock instead of capturing it in `finishWriting`'s
    /// `@Sendable` callback.
    private func recordingWriterDidFinish(
        url: URL,
        callback: (@Sendable (URL, String?) -> Void)?
    ) {
        lock.lock()
        let message = writer?.status == .failed ? writer?.error?.localizedDescription : nil
        resetRecordingStateLocked()
        lock.unlock()
        callback?(url, message)
    }

    // MARK: Sample delegate

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output is AVCaptureVideoDataOutput {
            lock.withLock { latestImageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) }
            serveScreenshot(sampleBuffer)
            appendVideo(sampleBuffer)
        } else if output is AVCaptureAudioDataOutput {
            appendAudio(sampleBuffer)
        }
    }

    private func serveScreenshot(_ sampleBuffer: CMSampleBuffer) {
        let continuations = lock.withLock { () -> [CheckedContinuation<CGImage, Error>] in
            guard !pending.isEmpty else { return [] }
            let list = Array(pending.values)
            pending.removeAll()
            return list
        }
        guard !continuations.isEmpty else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let image = cgImage(from: imageBuffer) else {
            continuations.forEach { $0.resume(throwing: CaptureFrameError.timedOut) }
            return
        }
        continuations.forEach { $0.resume(returning: image) }
    }

    private func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        if armed, writer == nil { buildWriter(from: sampleBuffer) }
        guard let writer, let videoInput, !finishing else {
            lock.unlock()
            return
        }
        if writer.status == .unknown {
            guard writer.startWriting() else {
                let failure = takeRecordingFailureLocked(writer.error?.localizedDescription ?? "The recording writer could not start.")
                lock.unlock()
                notifyRecordingFailure(failure)
                return
            }
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        }
        if writer.status == .writing, videoInput.isReadyForMoreMediaData, !videoInput.append(sampleBuffer) {
            let failure = takeRecordingFailureLocked(writer.error?.localizedDescription ?? "The recording writer rejected a video frame.")
            lock.unlock()
            notifyRecordingFailure(failure)
            return
        }
        lock.unlock()
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        // Only once the writer is live (video frame started the session) —
        // appending audio before `startSession` would fail.
        guard let writer, let audioInput, !finishing,
              writer.status == .writing, audioInput.isReadyForMoreMediaData else {
            lock.unlock()
            return
        }
        if !audioInput.append(sampleBuffer) {
            let failure = takeRecordingFailureLocked(writer.error?.localizedDescription ?? "The recording writer rejected an audio frame.")
            lock.unlock()
            notifyRecordingFailure(failure)
            return
        }
        lock.unlock()
    }

    /// Build the writer sized to the device's real frame dimensions. Called
    /// with `lock` held, on the first video sample of a recording.
    private func buildWriter(from sampleBuffer: CMSampleBuffer) {
        guard let url = recordingURL else { return }
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            failBuildWriterLocked(url: url, message: "Could not read the first video frame's format.")
            return
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(dimensions.width),
                AVVideoHeightKey: Int(dimensions.height),
            ])
            videoInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(videoInput) else {
                throw NSError(
                    domain: "app.blau.pilot.capture",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "The recording writer cannot accept the video format."]
                )
            }
            writer.add(videoInput)
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: 128_000,
            ])
            audioInput.expectsMediaDataInRealTime = true
            if writer.canAdd(audioInput) { writer.add(audioInput) }
            self.writer = writer
            self.videoInput = videoInput
            self.audioInput = audioInput
        } catch {
            failBuildWriterLocked(url: url, message: "Could not create recording: \(error.localizedDescription)")
        }
    }

    private func failBuildWriterLocked(url: URL, message: String) {
        let callback = onFinish
        armed = false
        recordingURL = nil
        DispatchQueue.global(qos: .userInitiated).async { callback?(url, message) }
    }

    private typealias RecordingFailure = (url: URL, callback: @Sendable (URL, String?) -> Void, message: String)

    private func resetRecordingStateLocked() {
        writer = nil
        videoInput = nil
        audioInput = nil
        recordingURL = nil
        armed = false
        finishing = false
    }

    /// Takes and clears recording state while `lock` is held. The callback is
    /// always invoked after unlocking so UI work can never re-enter the writer.
    private func takeRecordingFailureLocked(_ message: String) -> RecordingFailure? {
        let failure: RecordingFailure? = if let url = recordingURL ?? writer?.outputURL, let callback = onFinish {
            (url, callback, message)
        } else {
            nil
        }
        writer?.cancelWriting()
        resetRecordingStateLocked()
        return failure
    }

    private func notifyRecordingFailure(_ failure: RecordingFailure?) {
        guard let failure else { return }
        failure.callback(failure.url, failure.message)
    }
}
