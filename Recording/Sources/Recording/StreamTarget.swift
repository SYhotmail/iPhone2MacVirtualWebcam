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
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let format = Self.formats[scheme],
              let host = components.host, !host.isEmpty else {
            return nil
        }
        // FFmpeg's UDP default (1472 bytes) splits transport-stream packets across datagrams; players expect
        // whole 188-byte packets in each.
        if scheme == "udp", !(components.queryItems ?? []).contains(where: { $0.name == "pkt_size" }) {
            components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "pkt_size", value: "1316")]
        }
        guard let url = components.url else { return nil }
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

    /// `text` with this URL's secret parts (an RTMP stream key, a query) hidden.
    func redact(_ text: String) -> String {
        var result = text.replacingOccurrences(of: url.absoluteString, with: redacted)
        if format == "flv", url.lastPathComponent.count >= 3, url.path.count > 1 {
            result = result.replacingOccurrences(of: url.lastPathComponent, with: "****")
        }
        if let query = url.query, !query.isEmpty {
            result = result.replacingOccurrences(of: query, with: "****")
        }
        return result
    }
}
