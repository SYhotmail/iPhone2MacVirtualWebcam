import Foundation

/// Writes the segments as a live HLS stream (fragmented MP4) into a folder: `init.mp4`, `segment-<n>.m4s` and
/// `live.m3u8`, keeping the last `windowSize` segments. `finish` ends the playlist.
///
/// Runs on its own serial queue, so blocking file writes never occupy the shared concurrency pool.
public actor HLSPlaylistWriter: SegmentConsumer {
    public static let playlistName = "live.m3u8"
    static let initName = "init.mp4"

    public nonisolated let directory: URL
    private let windowSize: Int
    private let queue = DispatchSerialQueue(label: "recording.hls-writer")
    private var window = [(index: Int, duration: Double)]()
    private var nextIndex = 0
    private var targetDuration = 1

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    public init(directory: URL, windowSize: Int = 12) throws { // 12 × 0.5 s ≈ 6 s
        self.directory = directory
        self.windowSize = windowSize
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func receive(_ segment: MediaSegment) {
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

    public func finish() {
        writePlaylist(ended: true)
    }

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
