import CoreMedia
import QuartzCore

/// A `CMSampleBuffer` handed across concurrency domains; the buffer itself is never mutated.
///
/// `@unchecked` because CoreMedia marks `CMSampleBuffer`'s `Sendable` conformance unavailable
/// (its attachments are mutable), and the buffer must cross from the receiver to the virtual
/// camera sink. Wrapped buffers are finished: nobody changes them or their attachments afterwards.
public struct SendableSampleBuffer: @unchecked Sendable {
    public let value: CMSampleBuffer

    public init(value: CMSampleBuffer) {
        self.value = value
    }

    /// Wraps a decoded frame for display now (the Mac shows frames as they arrive).
    public init?(pixelBuffer: CVPixelBuffer) {
        var format: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &format
        ) == noErr, let format else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let attachment = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                attachment,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        value = sampleBuffer
    }
}
