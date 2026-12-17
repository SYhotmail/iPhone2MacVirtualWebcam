@preconcurrency import AVFoundation
import CoreMedia
import UniformTypeIdentifiers

/// Encodes the phone's video and audio once, into fragmented-MP4 segments for every consumer.
///
/// `AVAssetWriter` runs in its HLS segment mode (no output file): H.264 + AAC, a segment about every second, each
/// starting with a keyframe. The session starts at the first video frame. From then on a 10 ms timer appends audio
/// from an `AudioPump` (phone samples or silence), timed from the first frame on the host clock, so the audio
/// track is continuous whether or not the phone sends audio. Frames arriving while the encoder is busy are dropped,
/// never waited for.
public final class SegmentEncoder: NSObject, @unchecked Sendable, AVAssetWriterDelegate {
    public static let videoBitRate = 6_000_000
    public static let audioBitRate = 128_000
    static let segmentInterval = CMTime(value: 1, timescale: 1)
    private static let audioChunkFrames = 480 // 10 ms

    private let consumers: [SegmentConsumer]
    private let pump = AudioPump()
    private let queue = DispatchQueue(label: "recording.encoder")
    // Confined to `queue`.
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var audioTimer: DispatchSourceTimer?
    private var startTime = CMTime.invalid
    private var audioFramesWritten: Int64 = 0
    private var isFinishing = false

    public init(consumers: [SegmentConsumer]) {
        self.consumers = consumers
    }

    /// Appends an effect-processed frame (PTS on the host clock). Returns at once.
    public func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        let buffer = UncheckedSampleBuffer(value: sampleBuffer)
        queue.async { [self] in
            guard !isFinishing else { return }
            if writer == nil, !start(with: buffer.value) { return }
            guard let videoInput, videoInput.isReadyForMoreMediaData else { return }
            videoInput.append(buffer.value)
        }
    }

    /// Queues decoded phone audio; it is written on the encoder's own audio clock.
    public func appendAudio(_ buffer: AVAudioPCMBuffer) {
        pump.enqueue(buffer)
    }

    /// Finishes the last segment and then every consumer.
    public func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                isFinishing = true
                audioTimer?.cancel()
                audioTimer = nil
                guard let writer, writer.status == .writing else {
                    continuation.resume()
                    return
                }
                writeAudio(upTo: CMClockGetTime(CMClockGetHostTimeClock()))
                videoInput?.markAsFinished()
                audioInput?.markAsFinished()
                writer.finishWriting { continuation.resume() }
            }
        }
        for consumer in consumers {
            await consumer.finish()
        }
    }

    // MARK: - Queue-confined

    private func start(with firstFrame: CMSampleBuffer) -> Bool {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(firstFrame) else { return false }
        let pts = CMSampleBufferGetPresentationTimeStamp(firstFrame)
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = Self.segmentInterval
        writer.initialSegmentStartTime = pts
        writer.delegate = self

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: CVPixelBufferGetWidth(imageBuffer),
            AVVideoHeightKey: CVPixelBufferGetHeight(imageBuffer),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Self.videoBitRate,
                AVVideoMaxKeyFrameIntervalDurationKey: 1,
                AVVideoExpectedSourceFrameRateKey: 30,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioPump.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: Self.audioBitRate,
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

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.writeAudio(upTo: CMClockGetTime(CMClockGetHostTimeClock()))
        }
        timer.resume()
        audioTimer = timer
        return true
    }

    /// Appends whole 10 ms chunks until the audio track reaches `hostTime`.
    private func writeAudio(upTo hostTime: CMTime) {
        guard let audioInput, startTime.isValid else { return }
        let chunk = Int64(Self.audioChunkFrames)
        let due = Int64((hostTime - startTime).seconds * AudioPump.sampleRate)
        while audioFramesWritten + chunk <= due {
            let pts = startTime + CMTime(value: audioFramesWritten, timescale: CMTimeScale(AudioPump.sampleRate))
            guard audioInput.isReadyForMoreMediaData,
                  let buffer = pump.take(frameCount: Self.audioChunkFrames, presentationTime: pts) else { return }
            audioInput.append(buffer)
            audioFramesWritten += chunk
        }
    }

    // MARK: - AVAssetWriterDelegate

    public func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                            segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        let segment: MediaSegment
        switch segmentType {
        case .initialization:
            segment = MediaSegment(kind: .initialization, data: segmentData, duration: nil)
        case .separable:
            let duration = segmentReport?.trackReports.map(\.duration.seconds).max()
            segment = MediaSegment(kind: .media, data: segmentData, duration: duration)
        @unknown default:
            return
        }
        for consumer in consumers {
            consumer.receive(segment)
        }
    }
}

/// A sample buffer handed to the encoder's queue; it isn't mutated.
private struct UncheckedSampleBuffer: @unchecked Sendable {
    let value: CMSampleBuffer
}
