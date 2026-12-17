import Foundation

/// Appends every segment to one MP4 file. Init + media segments back to back are a fragmented MP4, so the file
/// plays up to its last complete segment even if the app stops without finishing.
public final class FileSegmentWriter: SegmentConsumer, @unchecked Sendable {
    public let fileURL: URL
    /// Called once, on the writer's queue, when a write fails; later segments are dropped.
    public var onError: (@Sendable (Error) -> Void)?

    private let queue = DispatchQueue(label: "recording.file-writer")
    // Confined to `queue`.
    private var handle: FileHandle?

    /// Creates the file (and its folder), replacing any file at `fileURL`.
    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        handle = try FileHandle(forWritingTo: fileURL)
    }

    public func receive(_ segment: MediaSegment) {
        queue.async { [self] in
            guard let handle else { return }
            do {
                try handle.write(contentsOf: segment.data)
            } catch {
                try? handle.close()
                self.handle = nil
                onError?(error)
            }
        }
    }

    public func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                try? handle?.close()
                handle = nil
                continuation.resume()
            }
        }
    }
}
