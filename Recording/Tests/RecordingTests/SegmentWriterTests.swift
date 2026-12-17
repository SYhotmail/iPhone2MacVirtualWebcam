@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import Recording

@Suite("Segment writers", .serialized)
struct SegmentWriterTests {
    private func segment(_ kind: MediaSegment.Kind, _ bytes: [UInt8], duration: Double? = nil) -> MediaSegment {
        MediaSegment(kind: kind, data: Data(bytes), duration: kind == .media ? (duration ?? 1) : nil)
    }

    @Test func fileWriterAppendsInOrder() async throws {
        let url = TestMedia.temporaryURL("nested/out.mp4")
        let writer = try FileSegmentWriter(fileURL: url)
        await writer.receive(segment(.initialization, [1, 2]))
        await writer.receive(segment(.media, [3]))
        await writer.receive(segment(.media, [4, 5]))
        await writer.finish()
        #expect(try Data(contentsOf: url) == Data([1, 2, 3, 4, 5]))
    }

    @Test(.timeLimit(.minutes(1)))
    func truncatedFileStillPlays() async throws {
        let url = TestMedia.temporaryURL("recording.mp4")
        let copy = TestMedia.temporaryURL("copy.mp4")
        let encoder = SegmentEncoder(consumers: [try FileSegmentWriter(fileURL: url)])
        try await TestMedia.encode(seconds: 3, withAudio: true, into: encoder) {
            try await Task.sleep(for: .milliseconds(300))
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: copy)
        }
        let duration = try await AVURLAsset(url: copy).load(.duration).seconds
        #expect(duration >= 1)
    }

    @Test func playlistSlidesWindow() async throws {
        let directory = TestMedia.temporaryURL("hls")
        let writer = try HLSPlaylistWriter(directory: directory, windowSize: 6)
        await writer.receive(segment(.initialization, [0]))
        for index in 0..<8 {
            await writer.receive(segment(.media, [UInt8(index)], duration: index == 3 ? 1.2 : 1.0))
        }
        await writer.finish()

        let playlist = try String(contentsOf: directory.appendingPathComponent("live.m3u8"), encoding: .utf8)
        #expect(playlist.hasPrefix("#EXTM3U\n#EXT-X-VERSION:7\n"))
        #expect(playlist.contains("#EXT-X-TARGETDURATION:2\n"))
        #expect(playlist.contains("#EXT-X-MEDIA-SEQUENCE:2\n"))
        #expect(playlist.contains("#EXT-X-MAP:URI=\"init.mp4\"\n"))
        #expect(playlist.components(separatedBy: "#EXTINF:").count - 1 == 6)
        #expect(playlist.contains("#EXTINF:1.200,\nsegment-3.m4s\n"))
        let files = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
        #expect(files == Set(["init.mp4", "live.m3u8"] + (2..<8).map { "segment-\($0).m4s" }))
        #expect(try Data(contentsOf: directory.appendingPathComponent("segment-7.m4s")) == Data([7]))
    }

    @Test func playlistEndsOnFinish() async throws {
        let directory = TestMedia.temporaryURL("hls")
        let writer = try HLSPlaylistWriter(directory: directory)
        await writer.receive(segment(.initialization, [0]))
        await writer.receive(segment(.media, [1]))
        await writer.finish()
        let playlist = try String(contentsOf: directory.appendingPathComponent("live.m3u8"), encoding: .utf8)
        #expect(playlist.hasSuffix("#EXT-X-ENDLIST\n"))
    }

    @Test(.timeLimit(.minutes(1)))
    func slowConsumerDoesNotBlockEncoder() async throws {
        let collector = CollectingConsumer()
        let encoder = SegmentEncoder(consumers: [SlowConsumer(), collector])
        let start = ContinuousClock.now
        for _ in 0..<90 {
            encoder.appendVideo(TestMedia.bgraFrame(pts: TestMedia.hostTime))
            try await Task.sleep(for: .milliseconds(33))
        }
        #expect(ContinuousClock.now - start < .milliseconds(3_500))
        await encoder.finish()
        #expect(await collector.isFinished)
    }
}

/// A consumer that takes two seconds per segment.
private actor SlowConsumer: SegmentConsumer {
    func receive(_ segment: MediaSegment) async { try? await Task.sleep(for: .seconds(2)) }
    func finish() {}
}
