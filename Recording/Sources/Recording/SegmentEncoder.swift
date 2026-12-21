import AVFoundation
import CoreMedia
import Synchronization
import UniformTypeIdentifiers

/// Encodes the phone's video and audio once, into fragmented-MP4 segments for every consumer.
///
/// `AVAssetWriter` runs in its HLS segment mode (no output file): H.264 + AAC, a segment about every half second, each
/// starting with a keyframe. The session starts at the first video frame. From then on a 10 ms loop appends audio
/// from an `AudioPump` (phone samples or silence), timed from the first frame on the host clock, so the audio track
/// is continuous whether or not the phone sends audio. Frames arriving while the writer is busy are dropped, never
/// waited for. Each consumer gets the segments through its own unbounded stream, so a slow one delays only itself.
///
/// `appendVideo` is synchronous (it's called from the frame pipeline); the writer's state lives behind a `Mutex`, and
/// appending to a real-time `AVAssetWriterInput` doesn't block. AVFoundation's writer objects aren't `Sendable`; the
/// `Mutex` keeps them in its own isolation region, so the compiler checks they never escape it.
public final class SegmentEncoder: Sendable {
    public static let videoBitRate = 6_000_000
    public static let audioBitRate = 128_000
    static let segmentInterval = CMTime(value: 1, timescale: 2) // 0.5 s: outputs lag live by about this much
    static let audioChunkFrames = 480 // 10 ms

    private let pump = AudioPump()
    private let segments: SegmentDelegate
    private let deliveries: [Task<Void, Never>]
    private let state = Mutex(WriterState())

    public init(consumers: [any SegmentConsumer]) {
        var continuations = [AsyncStream<MediaSegment>.Continuation]()
        var deliveries = [Task<Void, Never>]()
        for consumer in consumers {
            let (stream, continuation) = AsyncStream.makeStream(of: MediaSegment.self)
            continuations.append(continuation)
            deliveries.append(Task {
                for await segment in stream {
                    await consumer.receive(segment)
                }
                await consumer.finish()
            })
        }
        segments = SegmentDelegate(continuations: continuations)
        self.deliveries = deliveries
    }

    /// Appends an effect-processed frame (PTS on the host clock). Returns at once. The frame is only read, so the
    /// caller may hand the same frame to other readers (the virtual camera).
    public func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        let frame = SharedFrame(buffer: sampleBuffer)
        state.withLock { state in
            // Started and stored under one lock, so `finish` always finds the loop to cancel.
            if state.appendVideo(frame.buffer, delegate: segments) {
                state.audioLoop = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(10))
                        guard let self else { return }
                        self.writeAudio()
                    }
                }
            }
        }
    }

    /// Queues decoded phone audio; it is written on the encoder's own audio clock.
    public func appendAudio(_ buffer: AVAudioPCMBuffer) {
        pump.enqueue(buffer)
    }

    /// Finishes the last segment, then every consumer.
    public func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            state.withLock { state in
                state.finish(pump: pump) { continuation.resume() }
            }
        }
        segments.finish()
        for delivery in deliveries {
            await delivery.value
        }
    }

    private func writeAudio() {
        state.withLock { $0.writeAudio(upTo: CMClockGetTime(CMClockGetHostTimeClock()), pump: pump) }
    }
}

/// A frame the writer keeps while the caller hands the same frame to other readers (the virtual camera).
///
/// `@unchecked` because CoreMedia marks `CMSampleBuffer` non-`Sendable`, and the caller keeps the frame, so it can't be
/// passed as `sending` into the writer's `Mutex`. A ready sample buffer is immutable, CoreMedia allows reading it from
/// any thread, and neither side changes it.
private struct SharedFrame: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

/// The writer and its inputs; only reachable through `SegmentEncoder`'s `Mutex`.
private struct WriterState {
    var writer: AVAssetWriter?
    var videoInput: AVAssetWriterInput?
    var audioInput: AVAssetWriterInput?
    var audioLoop: Task<Void, Never>?
    var startTime = CMTime.invalid
    var audioFramesWritten: Int64 = 0
    var isFinishing = false

    /// Appends the frame, starting the writer with the first one. Returns whether it started.
    mutating func appendVideo(_ sampleBuffer: CMSampleBuffer, delegate: SegmentDelegate) -> Bool {
        guard !isFinishing else { return false }
        let isFirst = writer == nil
        if isFirst, !start(with: sampleBuffer, delegate: delegate) { return false }
        if let videoInput, videoInput.isReadyForMoreMediaData {
            videoInput.append(sampleBuffer)
        }
        return isFirst
    }

    /// Stops the audio loop and finishes writing; `completion` runs when the last segment is out (at once if the
    /// writer never started).
    mutating func finish(pump: AudioPump, completion: @escaping @Sendable () -> Void) {
        isFinishing = true
        audioLoop?.cancel()
        audioLoop = nil
        guard let writer, writer.status == .writing else { return completion() }
        writeAudio(upTo: CMClockGetTime(CMClockGetHostTimeClock()), pump: pump)
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting(completionHandler: completion)
    }

    /// Appends whole 10 ms chunks until the audio track reaches `hostTime`.
    mutating func writeAudio(upTo hostTime: CMTime, pump: AudioPump) {
        guard let audioInput, startTime.isValid else { return }
        let chunk = Int64(SegmentEncoder.audioChunkFrames)
        let due = Int64((hostTime - startTime).seconds * AudioPump.sampleRate)
        while audioFramesWritten + chunk <= due {
            let pts = startTime + CMTime(value: audioFramesWritten, timescale: CMTimeScale(AudioPump.sampleRate))
            guard audioInput.isReadyForMoreMediaData,
                  let buffer = pump.take(frameCount: SegmentEncoder.audioChunkFrames, presentationTime: pts) else { return }
            audioInput.append(buffer)
            audioFramesWritten += chunk
        }
    }

    private mutating func start(with firstFrame: CMSampleBuffer, delegate: SegmentDelegate) -> Bool {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(firstFrame) else { return false }
        let pts = CMSampleBufferGetPresentationTimeStamp(firstFrame)
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = SegmentEncoder.segmentInterval
        writer.initialSegmentStartTime = pts
        writer.delegate = delegate

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: CVPixelBufferGetWidth(imageBuffer),
            AVVideoHeightKey: CVPixelBufferGetHeight(imageBuffer),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: SegmentEncoder.videoBitRate,
                AVVideoMaxKeyFrameIntervalDurationKey: SegmentEncoder.segmentInterval.seconds, // each segment starts on a keyframe
                AVVideoExpectedSourceFrameRateKey: 30,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioPump.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: SegmentEncoder.audioBitRate,
        ])
        audio.expectsMediaDataInRealTime = true
        guard writer.canAdd(video), writer.canAdd(audio) else { return false }
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else {
            debugPrint("❌ Recording encoder failed to start:", writer.error as Any)
            return false
        }
        writer.startSession(atSourceTime: pts)
        self.writer = writer
        videoInput = video
        audioInput = audio
        startTime = pts
        return true
    }
}

/// Hands `AVAssetWriter`'s segments to the consumers' streams (called on the writer's own thread).
private final class SegmentDelegate: NSObject, AVAssetWriterDelegate, Sendable {
    private let continuations: [AsyncStream<MediaSegment>.Continuation]

    init(continuations: [AsyncStream<MediaSegment>.Continuation]) {
        self.continuations = continuations
    }

    func finish() {
        continuations.forEach { $0.finish() }
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        let segment: MediaSegment
        switch segmentType {
        case .initialization:
            segment = MediaSegment(kind: .initialization, data: segmentData, duration: nil)
        case .separable:
            segment = MediaSegment(kind: .media, data: segmentData,
                                   duration: segmentReport?.trackReports.map(\.duration.seconds).max())
        @unknown default:
            return
        }
        continuations.forEach { $0.yield(segment) }
    }
}
