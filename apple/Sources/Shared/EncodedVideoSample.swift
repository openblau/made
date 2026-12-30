import CoreMedia
import Foundation

/// Builds a one-sample `CMSampleBuffer` around an already-encoded, length-
/// prefixed (AVCC/HVCC) video access unit. It owns only block allocation,
/// the payload copy, sample creation, and attachments; callers keep format
/// creation, clocks, queue ownership, backpressure, and decoder recovery.
///
/// The payload is copied into CoreMedia-owned memory, so the returned sample
/// stays valid after the source `Data` is released or mutated.
enum EncodedVideoSample {
    enum Failure: Error, Equatable {
        case emptyPayload
        case blockBuffer(OSStatus)
        case copy(OSStatus)
        case sampleBuffer(OSStatus)
    }

    /// Per-sample attachments, chosen explicitly by each caller.
    struct Attachments: Equatable, Sendable {
        /// Sets `kCMSampleAttachmentKey_DisplayImmediately`.
        var displayImmediately: Bool
        /// Sets `kCMSampleAttachmentKey_NotSync`. Leaving it false omits the
        /// key, which CoreMedia reads as a sync sample.
        var notSync: Bool

        /// Display on arrival, flagging non-keyframes as not sync.
        static func displayImmediately(isSync: Bool) -> Attachments {
            Attachments(displayImmediately: true, notSync: !isSync)
        }
    }

    static func make(
        payload: Data,
        format: CMFormatDescription,
        timing: CMSampleTimingInfo,
        attachments: Attachments
    ) throws(Failure) -> CMSampleBuffer {
        guard !payload.isEmpty else { throw .emptyPayload }
        let byteCount = payload.count

        guard let memoryBlock = CFAllocatorAllocate(kCFAllocatorDefault, byteCount, 0) else {
            throw .blockBuffer(kCMBlockBufferBlockAllocationFailedErr)
        }
        payload.copyBytes(to: memoryBlock.assumingMemoryBound(to: UInt8.self), count: byteCount)

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: memoryBlock,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            CFAllocatorDeallocate(kCFAllocatorDefault, memoryBlock)
            throw .blockBuffer(blockStatus)
        }

        let sampleBuffer = try makeSampleBuffer(
            blockBuffer: blockBuffer,
            byteCount: byteCount,
            format: format,
            timing: timing,
            attachments: attachments
        )
        return sampleBuffer
    }

    /// Zero-copy variant for callers whose `payload` is an immutable `Data`
    /// (or slice) owned by CoreMedia until the returned `CMSampleBuffer` is
    /// released. Retains the backing `NSData` via `CMBlockBufferCustomBlockSource`
    /// instead of allocating and copying the full HEVC access unit.
    static func makeZeroCopy(
        retaining payload: Data,
        format: CMFormatDescription,
        timing: CMSampleTimingInfo,
        attachments: Attachments
    ) throws(Failure) -> CMSampleBuffer {
        guard !payload.isEmpty else { throw .emptyPayload }
        let byteCount = payload.count
        let nsData = payload as NSData
        guard nsData.length == byteCount else {
            return try make(payload: payload, format: format, timing: timing, attachments: attachments)
        }

        let retained = Unmanaged.passRetained(nsData)
        var blockSource = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion,
            AllocateBlock: nil,
            FreeBlock: { refCon, _, _ in
                guard let refCon else { return }
                Unmanaged<NSData>.fromOpaque(refCon).release()
            },
            refCon: retained.toOpaque()
        )
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: UnsafeMutableRawPointer(mutating: nsData.bytes),
            blockLength: byteCount,
            blockAllocator: nil,
            customBlockSource: &blockSource,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            retained.release()
            throw .blockBuffer(blockStatus)
        }

        return try makeSampleBuffer(
            blockBuffer: blockBuffer,
            byteCount: byteCount,
            format: format,
            timing: timing,
            attachments: attachments
        )
    }

    private static func makeSampleBuffer(
        blockBuffer: CMBlockBuffer,
        byteCount: Int,
        format: CMFormatDescription,
        timing: CMSampleTimingInfo,
        attachments: Attachments
    ) throws(Failure) -> CMSampleBuffer {
        var timing = timing
        var sampleSize = byteCount
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { throw .sampleBuffer(sampleStatus) }

        apply(attachments, to: sampleBuffer)
        return sampleBuffer
    }

    private static func apply(_ attachments: Attachments, to sampleBuffer: CMSampleBuffer) {
        guard attachments.displayImmediately || attachments.notSync,
              let array = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(array) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
        if attachments.displayImmediately {
            setTrue(kCMSampleAttachmentKey_DisplayImmediately, in: dictionary)
        }
        if attachments.notSync {
            setTrue(kCMSampleAttachmentKey_NotSync, in: dictionary)
        }
    }

    private static func setTrue(_ key: CFString, in dictionary: CFMutableDictionary) {
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(key).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }
}
