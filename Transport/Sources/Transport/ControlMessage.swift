import Foundation

/// A message on the control stream once the receiver accepted the `PairingHello`, sent as JSON in a
/// `FramePacket`. It carries WebRTC signaling (media itself travels over WebRTC) and keepalives.
///
/// The sender offers; the receiver answers. ICE candidates trickle both ways.
public enum ControlMessage: Sendable, Equatable {
    case offer(sdp: String)
    case answer(sdp: String)
    case candidate(IceCandidate)
    /// Sent by the sender every `FrameStreamClient.keepaliveInterval` so the receiver can tell
    /// a live session from a dead one, and so the idle control stream isn't closed.
    case ping

    public struct IceCandidate: Codable, Sendable, Equatable {
        /// The `candidate:` attribute line, as WebRTC produces it.
        public var sdp: String
        public var sdpMid: String?
        public var sdpMLineIndex: Int32

        public init(sdp: String, sdpMid: String?, sdpMLineIndex: Int32) {
            self.sdp = sdp
            self.sdpMid = sdpMid
            self.sdpMLineIndex = sdpMLineIndex
        }
    }

    /// SDP offers for audio + video stay well under this.
    public static let maximumEncodedSize = 64 * 1024

    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }
}

extension ControlMessage: Codable {
    private enum Kind: String, Codable {
        case offer, answer, candidate, ping
    }

    private enum CodingKeys: String, CodingKey {
        case type, sdp, candidate, sdpMid, sdpMLineIndex
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .offer:
            self = .offer(sdp: try container.decode(String.self, forKey: .sdp))
        case .answer:
            self = .answer(sdp: try container.decode(String.self, forKey: .sdp))
        case .candidate:
            self = .candidate(IceCandidate(
                sdp: try container.decode(String.self, forKey: .candidate),
                sdpMid: try container.decodeIfPresent(String.self, forKey: .sdpMid),
                sdpMLineIndex: try container.decode(Int32.self, forKey: .sdpMLineIndex)
            ))
        case .ping:
            self = .ping
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .offer(let sdp):
            try container.encode(Kind.offer, forKey: .type)
            try container.encode(sdp, forKey: .sdp)
        case .answer(let sdp):
            try container.encode(Kind.answer, forKey: .type)
            try container.encode(sdp, forKey: .sdp)
        case .candidate(let candidate):
            try container.encode(Kind.candidate, forKey: .type)
            try container.encode(candidate.sdp, forKey: .candidate)
            try container.encodeIfPresent(candidate.sdpMid, forKey: .sdpMid)
            try container.encode(candidate.sdpMLineIndex, forKey: .sdpMLineIndex)
        case .ping:
            try container.encode(Kind.ping, forKey: .type)
        }
    }
}
