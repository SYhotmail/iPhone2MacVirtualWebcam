@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import Recording

@Suite("Segment encoder", .serialized)
struct SegmentEncoderTests {
    @Test(.timeLimit(.minutes(1)))
    func firstSegmentIsInitializationThenMedia() async throws {
        let consumer = CollectingConsumer()
        try await TestMedia.encode(seconds: 3, withAudio: true, into: SegmentEncoder(consumers: [consumer]))

        let segments = await consumer.segments
        #expect(segments.first?.kind == .initialization)
        let media = segments.dropFirst()
        // Half-second pieces keep the forwarded and HLS streams close to live.
        #expect(media.count >= 5)
        #expect(media.allSatisfy { $0.kind == .media })
        #expect(media.allSatisfy { ($0.duration ?? 0) > 0 && ($0.duration ?? 9) <= 0.6 })
        #expect(await consumer.isFinished)
    }

    @Test(.timeLimit(.minutes(1)))
    func concatenatedSegmentsAreAPlayableMovie() async throws {
        let consumer = CollectingConsumer()
        try await TestMedia.encode(seconds: 3, withAudio: true, into: SegmentEncoder(consumers: [consumer]))
        let url = TestMedia.temporaryURL("movie.mp4")
        try await consumer.writeMovie(to: url)

        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(video.count == 1)
        #expect(audio.count == 1)
        let videoFormat = try #require(try await video.first?.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(videoFormat) == kCMVideoCodecType_H264)
        let dimensions = CMVideoFormatDescriptionGetDimensions(videoFormat)
        #expect(dimensions.width == 1280 && dimensions.height == 720)
        let audioFormat = try #require(try await audio.first?.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(audioFormat) == kAudioFormatMPEG4AAC)
        let duration = try await asset.load(.duration).seconds
        #expect((2.5...3.5).contains(duration))
    }

    @Test(.timeLimit(.minutes(1)))
    func encodesSilenceWhenNoAudio() async throws {
        let consumer = CollectingConsumer()
        try await TestMedia.encode(seconds: 3, withAudio: false, into: SegmentEncoder(consumers: [consumer]))
        let url = TestMedia.temporaryURL("silent.mp4")
        try await consumer.writeMovie(to: url)

        let asset = AVURLAsset(url: url)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audioDuration = try await audio.load(.timeRange).duration.seconds
        let videoDuration = try await video.load(.timeRange).duration.seconds
        #expect(abs(audioDuration - videoDuration) < 0.2)
    }

    @Test func finishWithoutFramesFinishesConsumers() async {
        let consumer = CollectingConsumer()
        await SegmentEncoder(consumers: [consumer]).finish()
        #expect(await consumer.segments.isEmpty)
        #expect(await consumer.isFinished)
    }
}
