import Foundation

/// Writes the segments as a live HLS stream (fragmented MP4) into a folder: `init.mp4`, `segment-<n>.m4s` and
/// `live.m3u8`, keeping the last `windowSize` segments. `finish` ends the playlist.
public final class HLSPlaylistWriter: SegmentConsumer, @unchecked Sendable {
    public static let playlistName = "live.m3u8"
    static let initName = "init.mp4"

    public let directory: URL
    private let windowSize: Int
    private let queue = DispatchQueue(label: "recording.hls-writer")
    // Confined to `queue`.
    private var window = [(index: Int, duration: Double)]()
    private var nextIndex = 0
    private var targetDuration = 1

    public init(directory: URL, windowSize: Int = 6) throws {
        self.directory = directory
        self.windowSize = windowSize
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func receive(_ segment: MediaSegment) {
        queue.async { [self] in
            switch segment.kind {
            case .initialization:
                write(segment.data, to: Self.initName)
            case .media:
                let index = nextIndex
                nextIndex += 1
                let duration = segment.duration ?? 1
                write(segment.data, to: Self.segmentName(index))
                window.append((index, duration))
                targetDuration = max(targetDuration, Int(duration.rounded(.up)))
                while window.count > windowSize {
                    let removed = window.removeFirst()
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.segmentName(removed.index)))
                }
                writePlaylist(ended: false)
            }
        }
    }

    public func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                writePlaylist(ended: true)
                continuation.resume()
            }
        }
    }

    // MARK: - Queue-confined

    private static func segmentName(_ index: Int) -> String {
        "segment-\(index).m4s"
    }

    private func write(_ data: Data, to name: String) {
        do {
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        } catch {
            debugPrint("❌ HLS couldn't write \(name):", error)
        }
    }

    private func writePlaylist(ended: Bool) {
        var playlist = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:\(targetDuration)
        #EXT-X-MEDIA-SEQUENCE:\(window.first?.index ?? nextIndex)
        #EXT-X-MAP:URI="\(Self.initName)"

        """
        for segment in window {
            playlist += "#EXTINF:\(String(format: "%.3f", segment.duration)),\n\(Self.segmentName(segment.index))\n"
        }
        if ended {
            playlist += "#EXT-X-ENDLIST\n"
        }
        write(Data(playlist.utf8), to: Self.playlistName)
    }
}
