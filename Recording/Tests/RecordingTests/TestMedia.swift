@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
@testable import Recording

/// Synthetic phone media for the encoder tests.
enum TestMedia {
    /// A solid 1280×720 `32BGRA` frame (what the effect pipeline hands the virtual camera) at `pts`.
    static func bgraFrame(pts: CMTime, width: Int = 1280, height: Int = 720) -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                            attributes as CFDictionary, &pixelBuffer)
        let buffer = pixelBuffer!
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0x80, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                     formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: format!, sampleTiming: &timing,
                                                 sampleBufferOut: &sampleBuffer)
        return sampleBuffer!
    }

    /// 10 ms of a 440 Hz tone, 48 kHz mono Int16, like one WebRTC audio callback.
    static func tone(frames: Int = 480) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames {
            buffer.int16ChannelData![0][index] = Int16(sin(Double(index) * 2 * .pi * 440 / 48_000) * 8_000)
        }
        return buffer
    }

    static var hostTime: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// Feeds `seconds` of 30 fps frames in real time (plus audio when asked), then finishes the encoder.
    static func encode(seconds: Double, withAudio: Bool, into encoder: SegmentEncoder,
                       beforeFinish: (() async throws -> Void)? = nil) async throws {
        let frameCount = Int(seconds * 30)
        for _ in 0..<frameCount {
            encoder.appendVideo(bgraFrame(pts: hostTime))
            if withAudio {
                encoder.appendAudio(tone())
                encoder.appendAudio(tone())
                encoder.appendAudio(tone())
            }
            try await Task.sleep(for: .milliseconds(33))
        }
        try await beforeFinish?()
        await encoder.finish()
    }

    static func temporaryURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
    }
}

/// Keeps every segment it receives.
final class CollectingConsumer: SegmentConsumer {
    private let state = OSAllocatedUnfairLock(initialState: (segments: [MediaSegment](), finished: false))

    var segments: [MediaSegment] { state.withLock { $0.segments } }
    var isFinished: Bool { state.withLock { $0.finished } }

    func receive(_ segment: MediaSegment) {
        state.withLock { $0.segments.append(segment) }
    }

    func finish() async {
        state.withLock { $0.finished = true }
    }

    /// Writes the init segment and media segments, in order, to a file.
    func writeMovie(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try segments.reduce(into: Data()) { $0.append($1.data) }.write(to: url)
    }
}
