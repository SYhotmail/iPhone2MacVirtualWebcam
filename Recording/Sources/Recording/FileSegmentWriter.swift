import Foundation

/// Appends every segment to one MP4 file. Init + media segments back to back are a fragmented MP4, so the file
/// plays up to its last complete segment even if the app stops without finishing.
///
/// Runs on its own serial queue, so blocking file writes never occupy the shared concurrency pool.
public actor FileSegmentWriter: SegmentConsumer {
    public nonisolated let fileURL: URL
    private let onError: @Sendable (any Error) -> Void
    private let queue = DispatchSerialQueue(label: "recording.file-writer")
    private var handle: FileHandle?

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Creates the file (and its folder), replacing any file at `fileURL`. `onError` is called once when a write
    /// fails; later segments are dropped.
    public init(fileURL: URL, onError: @escaping @Sendable (any Error) -> Void = { _ in }) throws {
        self.fileURL = fileURL
        self.onError = onError
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        handle = try FileHandle(forWritingTo: fileURL)
    }

    public func receive(_ segment: MediaSegment) {
        guard let handle else { return }
        do {
            try handle.write(contentsOf: segment.data)
        } catch {
            try? handle.close()
            self.handle = nil
            onError(error)
        }
    }

    public func finish() {
        try? handle?.close()
        handle = nil
    }
}
