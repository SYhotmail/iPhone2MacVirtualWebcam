import Foundation

/// Where FFmpeg pushes the stream, and the container FFmpeg wraps it in for that protocol.
public struct StreamTarget: Equatable, Sendable {
    public let url: URL
    /// The FFmpeg output format (`-f`).
    public let format: String

    private static let formats = [
        "rtmp": "flv",
        "rtmps": "flv",
        "rtp": "rtp_mpegts",
        "srt": "mpegts",
        "udp": "mpegts",
    ]

    /// Fails for anything but an `rtmp`, `rtmps`, `rtp`, `srt` or `udp` URL with a host.
    public init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let format = Self.formats[scheme],
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            return nil
        }
        self.url = url
        self.format = format
    }

    /// The URL for logs and the UI: an RTMP stream key (the last path component) and any query are hidden.
    public var redacted: String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "****" }
        if format == "flv", components.path.count > 1 {
            var parts = components.path.split(separator: "/", omittingEmptySubsequences: false)
            parts[parts.count - 1] = "****"
            components.path = parts.joined(separator: "/")
        }
        var result = components.string ?? "****"
        if components.query != nil, let queryStart = result.firstIndex(of: "?") {
            result = String(result[..<queryStart]) + "?****"
        }
        return result
    }
}
