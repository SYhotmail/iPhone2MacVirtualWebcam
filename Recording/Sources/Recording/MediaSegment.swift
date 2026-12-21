import Foundation

/// A piece of the fragmented MP4 the encoder produces: the initialization segment (`ftyp` + `moov`) once, then
/// media segments of about half a second each. Written back to back they form a playable MP4.
public struct MediaSegment: Sendable {
    public enum Kind: Sendable {
        case initialization
        case media
    }

    public let kind: Kind
    public let data: Data
    /// Seconds of media in the segment; nil for the initialization segment.
    public let duration: Double?

    public init(kind: Kind, data: Data, duration: Double?) {
        self.kind = kind
        self.data = data
        self.duration = duration
    }
}

/// Receives the encoder's segments, in order, through its own buffer: a slow consumer delays only itself.
/// `finish` is called once, after the last segment.
public protocol SegmentConsumer: Sendable {
    func receive(_ segment: MediaSegment) async
    func finish() async
}
