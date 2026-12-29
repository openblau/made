import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import Pilot

private final class MockAirPlaySampleSink: AirPlaySampleSink {
    var status: AVQueuedSampleBufferRenderingStatus = .rendering
    var requiresFlushToResumeDecoding = false
    var isReadyForMoreMediaData = true
    var flushCalls: [Bool] = []
    var enqueuedSamples: [CMSampleBuffer] = []

    func flushMedia(removingDisplayedImage: Bool) {
        flushCalls.append(removingDisplayedImage)
        requiresFlushToResumeDecoding = false
        if status == .failed { status = .unknown }
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        enqueuedSamples.append(sampleBuffer)
    }
}

final class AirPlayVideoRendererTests: XCTestCase {
    private static func annexB(_ strings: String...) -> Data {
        strings.reduce(into: Data()) { bytes, string in
            bytes.append(contentsOf: [0, 0, 0, 1])
            bytes.append(Data(base64Encoded: string)!)
        }
    }

    private static var portraitConfig: Data { annexB("Z0LACtonsBEAAAMAAQAAAwA8jxImoA==", "aM4PyA==") }
    private static var landscapeConfig: Data { annexB("Z0LACto1sBEAAAMAAQAAAwA8jxImoA==", "aM4PyA==") }
    private static var portraitKeyframe: Data { annexB("ZYiEOhGKAAIY8cAAQPY4AAh5SddddeA=") }
    private static var landscapeKeyframe: Data { annexB("ZYiEOhGKAAIxccAAQ8o4AAgFycnXXXg=") }
    private static var interframe: Data { annexB("QZogJo8=") }

    // Two synthetic solid-color H.264 frames (32x48 red, 48x32 blue), encoded
    // with x264 ultrafast/zerolatency. No device recordings or external tools
    // are needed at test time.
    @MainActor func testDecoderWaitsForKeyframeAndRecoversAfterRotationAndReset() async throws {
        let renderer = AirPlayVideoRenderer()
        try await Task.detached {
            XCTAssertFalse(try renderer.consume(Self.interframe))
            XCTAssertFalse(try renderer.consume(Self.portraitConfig))
            XCTAssertFalse(try renderer.consume(Self.interframe), "Configuration alone cannot decode reference frames")
            XCTAssertTrue(try renderer.consume(Self.portraitKeyframe))
            XCTAssertFalse(try renderer.consume(Self.portraitConfig))
            XCTAssertTrue(try renderer.consume(Self.interframe), "Repeated identical configuration must not reset the GOP")
            XCTAssertFalse(try renderer.consume(Self.landscapeConfig))
            XCTAssertFalse(try renderer.consume(Self.interframe), "Rotation requires a fresh keyframe")
            XCTAssertTrue(try renderer.consume(Self.landscapeKeyframe))
            renderer.reset()
            XCTAssertFalse(try renderer.consume(Self.interframe), "A previous connection must not seed a new decoder")
        }.value
    }

    @MainActor func testNotSyncFlagAndMonotonicPTSAcrossIDRAndInterframes() throws {
        let sink = MockAirPlaySampleSink()
        // Duplicate clock ticks prove the renderer still guarantees strictly
        // monotonic, non-zero PTS values even under burst arrival.
        let fixedTick = CMTime(value: 1_000_000_000, timescale: 1_000_000_000)
        let renderer = AirPlayVideoRenderer(
            layer: AVSampleBufferDisplayLayer(),
            sink: sink,
            clock: { fixedTick }
        )

        XCTAssertFalse(try renderer.consume(Self.portraitConfig))
        XCTAssertTrue(try renderer.consume(Self.portraitKeyframe))
        XCTAssertTrue(try renderer.consume(Self.interframe))
        XCTAssertTrue(try renderer.consume(Self.interframe))
        XCTAssertTrue(try renderer.consume(Self.portraitKeyframe))

        XCTAssertEqual(sink.enqueuedSamples.count, 4)

        func isNotSync(_ sample: CMSampleBuffer) -> Bool {
            guard let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
                  CFArrayGetCount(array) > 0 else { return false }
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFDictionary.self)
            guard let rawValue = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()) else {
                return false
            }
            return CFBooleanGetValue(unsafeBitCast(rawValue, to: CFBoolean.self))
        }

        XCTAssertFalse(isNotSync(sink.enqueuedSamples[0]), "IDR frame must be marked sync (NotSync == false)")
        XCTAssertTrue(isNotSync(sink.enqueuedSamples[1]), "Interframe must set kCMSampleAttachmentKey_NotSync = true")
        XCTAssertTrue(isNotSync(sink.enqueuedSamples[2]), "Interframe must set kCMSampleAttachmentKey_NotSync = true")
        XCTAssertFalse(isNotSync(sink.enqueuedSamples[3]), "Subsequent IDR frame must be marked sync")

        var previousPTS: CMTime = .zero
        for sample in sink.enqueuedSamples {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            XCTAssertTrue(pts.isValid && pts.isNumeric)
            XCTAssertGreaterThan(CMTimeCompare(pts, previousPTS), 0, "PTS must be strictly monotonic and non-zero")
            previousPTS = pts
        }
    }

    @MainActor func testRequiresFlushToResumeDecodingFlushesAndWaitsForNextIDR() throws {
        let sink = MockAirPlaySampleSink()
        let renderer = AirPlayVideoRenderer(layer: AVSampleBufferDisplayLayer(), sink: sink)

        XCTAssertFalse(try renderer.consume(Self.portraitConfig))
        XCTAssertTrue(try renderer.consume(Self.portraitKeyframe))
        XCTAssertTrue(try renderer.consume(Self.interframe))
        XCTAssertEqual(sink.enqueuedSamples.count, 2)
        let flushesBeforeSleep = sink.flushCalls.count

        // Simulate sleep/wake: status stays .rendering, only requiresFlushToResumeDecoding flips.
        sink.status = .rendering
        sink.requiresFlushToResumeDecoding = true

        XCTAssertFalse(try renderer.consume(Self.interframe), "P-frame after sleep/wake must trigger flush and wait for IDR")
        XCTAssertEqual(sink.flushCalls.count, flushesBeforeSleep + 1)
        XCTAssertEqual(sink.flushCalls.last, false, "Sleep/wake flush preserves last frame until next IDR")
        XCTAssertFalse(try renderer.consume(Self.interframe), "Subsequent P-frames stay dropped until an IDR arrives")
        XCTAssertEqual(sink.enqueuedSamples.count, 2)

        XCTAssertTrue(try renderer.consume(Self.portraitKeyframe), "Next IDR cleanly resumes decoding")
        XCTAssertTrue(try renderer.consume(Self.interframe), "P-frames resume after recovery IDR")
        XCTAssertEqual(sink.enqueuedSamples.count, 4)
    }

    func testPooledAVCCParsingMatchesFreshAccessUnit() throws {
        var pooled = Data()
        for payload in [Self.portraitConfig, Self.portraitKeyframe, Self.interframe, Self.landscapeConfig, Self.landscapeKeyframe] {
            let parsed = try payload.withUnsafeBytes { try AirPlayH264AccessUnit.parse($0, into: &pooled) }
            let fresh = try AirPlayH264AccessUnit(payload)
            XCTAssertEqual(parsed.parameterSets, fresh.parameterSets)
            XCTAssertEqual(parsed.isKeyframe, fresh.isKeyframe)
            XCTAssertEqual(pooled, fresh.sample)
        }
    }
}
