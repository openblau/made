import AVFoundation
import AppKit
import CoreMedia

/// Narrow seam over `AVSampleBufferVideoRenderer` so unit tests can inspect
/// enqueued sample metadata (PTS, `kCMSampleAttachmentKey_NotSync`) and drive
/// sleep/wake recovery (`requiresFlushToResumeDecoding`) without live hardware.
protocol AirPlaySampleSink: AnyObject {
    var status: AVQueuedSampleBufferRenderingStatus { get }
    var requiresFlushToResumeDecoding: Bool { get }
    var isReadyForMoreMediaData: Bool { get }
    func flushMedia(removingDisplayedImage: Bool)
    func enqueue(_ sampleBuffer: CMSampleBuffer)
}

extension AVSampleBufferVideoRenderer: AirPlaySampleSink {
    func flushMedia(removingDisplayedImage: Bool) {
        flush(removingDisplayedImage: removingDisplayedImage, completionHandler: nil)
    }
}

/// The layer is mounted by AppKit; its sampleBufferRenderer and all decoder
/// state are used only on the receiver's dedicated queue, never the main actor.
final class AirPlayVideoRenderer: @unchecked Sendable {
    let layer: AVSampleBufferDisplayLayer
    private let sink: any AirPlaySampleSink
    private let clock: @Sendable () -> CMTime
    private var sps = Data()
    private var pps = Data()
    /// Pooled AVCC conversion buffer reused across frames to avoid a heap
    /// allocation per frame on the video hot path.
    private var avccBuffer = Data()
    private var format: CMVideoFormatDescription?
    private var formatDimensionsValid = false
    private var needsKeyframe = true
    private var lastPTS: CMTime = .invalid

    @MainActor convenience init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        self.init(layer: layer, sink: layer.sampleBufferRenderer)
    }

    init(
        layer: AVSampleBufferDisplayLayer,
        sink: any AirPlaySampleSink,
        clock: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }
    ) {
        self.layer = layer
        self.sink = sink
        self.clock = clock
    }

    func consume(_ payload: Data) throws -> Bool {
        try payload.withUnsafeBytes { try consume($0) }
    }

    func consume(_ payload: UnsafeRawBufferPointer) throws -> Bool {
        let packet = try AirPlayH264AccessUnit.parse(payload, into: &avccBuffer)
        var changed = false
        for parameter in packet.parameterSets {
            if parameter.first.map({ $0 & 0x1F }) == 7, parameter != sps {
                sps = parameter
                changed = true
            } else if parameter.first.map({ $0 & 0x1F }) == 8, parameter != pps {
                pps = parameter
                changed = true
            }
        }
        if changed {
            let newFormat = makeFormat()
            format = newFormat
            if let newFormat {
                let dimensions = CMVideoFormatDescriptionGetDimensions(newFormat)
                formatDimensionsValid = dimensions.width > 0 && dimensions.height > 0
                    && dimensions.width <= 8192 && dimensions.height <= 8192
            } else {
                formatDimensionsValid = false
            }
            needsKeyframe = true
            sink.flushMedia(removingDisplayedImage: true)
        }
        guard let format, !avccBuffer.isEmpty else { return false }
        guard formatDimensionsValid else {
            throw AirPlayPacketDecoder.Failure.invalidPacket
        }
        if sink.status == .failed || sink.requiresFlushToResumeDecoding {
            sink.flushMedia(removingDisplayedImage: sink.status == .failed)
            needsKeyframe = true
        }
        guard sink.isReadyForMoreMediaData else {
            // A dropped reference frame invalidates the rest of its GOP.
            needsKeyframe = true
            return false
        }
        guard !needsKeyframe || packet.isKeyframe else { return false }
        let pts = nextPresentationTimeStamp()
        guard let sample = try? EncodedVideoSample.make(
            payload: avccBuffer,
            format: format,
            timing: CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: pts,
                decodeTimeStamp: .invalid
            ),
            attachments: .displayImmediately(isSync: packet.isKeyframe)
        ) else { return false }
        needsKeyframe = false
        sink.enqueue(sample)
        return true
    }

    func reset() {
        sps.removeAll()
        pps.removeAll()
        avccBuffer.removeAll(keepingCapacity: false)
        format = nil
        formatDimensionsValid = false
        needsKeyframe = true
        lastPTS = .invalid
        sink.flushMedia(removingDisplayedImage: true)
    }

    private func nextPresentationTimeStamp() -> CMTime {
        let minimumStep = CMTime(value: 1, timescale: 1_000_000_000)
        var pts = clock()
        if !pts.isValid || !pts.isNumeric || CMTimeCompare(pts, .zero) <= 0 {
            pts = lastPTS.isValid ? CMTimeAdd(lastPTS, minimumStep) : minimumStep
        } else if lastPTS.isValid, CMTimeCompare(pts, lastPTS) <= 0 {
            pts = CMTimeAdd(lastPTS, minimumStep)
        }
        lastPTS = pts
        return pts
    }

    private func makeFormat() -> CMVideoFormatDescription? {
        guard !sps.isEmpty, !pps.isEmpty else { return nil }
        return sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!,
                                ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                var result: CMVideoFormatDescription?
                guard CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &result
                ) == noErr else { return nil }
                return result
            }
        }
    }
}
