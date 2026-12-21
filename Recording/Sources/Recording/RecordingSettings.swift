import Foundation

/// Which outputs record or stream the phone. Changes take effect from the next phone stream.
public struct RecordingSettings: Codable, Equatable, Sendable {
    /// Save the phone's video (with the background effect) and audio to an MP4 in `~/Movies/Cam2Mac`.
    public var saveToFile = false
    /// Serve the stream to the local network as HLS.
    public var serveHLS = false
    /// Push the stream through FFmpeg to the URL kept in the Keychain.
    public var streamWithFFmpeg = false

    public init() {}

    /// Whether any output is on, so a phone stream needs an encoder.
    public var isEnabled: Bool {
        saveToFile || serveHLS || streamWithFFmpeg
    }
}
