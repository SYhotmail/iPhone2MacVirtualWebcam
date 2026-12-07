import Foundation
@preconcurrency import LiveKitWebRTC

/// WebRTC settings both apps share. LAN only: no STUN or TURN, so ICE uses host candidates.
enum MediaConfiguration {
    static let videoTrackID = "camera"
    static let audioTrackID = "microphone"
    /// A floor keeps the encoder at full resolution from the first frame instead of ramping up
    /// from 480×270 while bandwidth estimation warms up (Phase 0 spike).
    static let minimumVideoBitrate = 2_000_000
    static let maximumVideoBitrate = 6_000_000
    /// A session that hasn't connected by then is reported as failed, so the sender reconnects.
    static let connectTimeout: TimeInterval = 10

    private static let sslInitialized: Bool = LKRTCInitializeSSL()

    /// `playsAudio` is false on the Mac: nothing is ever played on its speakers.
    static func makeFactory(playsAudio: Bool) -> LKRTCPeerConnectionFactory {
        _ = sslInitialized
        let factory = LKRTCPeerConnectionFactory(
            audioDeviceModuleType: .audioEngine,
            bypassVoiceProcessing: false,
            encoderFactory: LKRTCDefaultVideoEncoderFactory(),
            decoderFactory: LKRTCDefaultVideoDecoderFactory(),
            audioProcessingModule: nil
        )
        if !playsAudio {
            // Renders offline: decoded remote audio still reaches track renderers (Phase 0 spike).
            _ = factory.audioDeviceModule.setManualRenderingMode(true)
        }
        return factory
    }

    static func makeRTCConfiguration() -> LKRTCConfiguration {
        let configuration = LKRTCConfiguration()
        configuration.iceServers = []
        configuration.sdpSemantics = .unifiedPlan
        configuration.bundlePolicy = .maxBundle
        configuration.rtcpMuxPolicy = .require
        configuration.tcpCandidatePolicy = .disabled
        configuration.continualGatheringPolicy = .gatherContinually
        return configuration
    }

    static let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    /// Puts H.264 (hardware on iOS, macOS and Android) first; H.265 decodes unreliably in this build.
    static func preferH264(on transceiver: LKRTCRtpTransceiver, factory: LKRTCPeerConnectionFactory) {
        let codecs = factory.rtpSenderCapabilities(forKind: kLKRTCMediaStreamTrackKindVideo).codecs
        let h264 = codecs.filter { $0.mimeType.caseInsensitiveCompare("video/H264") == .orderedSame }
        guard !h264.isEmpty else { return }
        try? transceiver.setCodecPreferences(h264 + codecs.filter { !h264.contains($0) }, error: ())
    }

    /// Keeps resolution under congestion (frame rate drops instead) and sets the bitrate range.
    static func applyVideoSenderParameters(to sender: LKRTCRtpSender) {
        let parameters = sender.parameters
        parameters.degradationPreference = NSNumber(value: LKRTCDegradationPreference.maintainResolution.rawValue)
        for encoding in parameters.encodings {
            encoding.minBitrateBps = NSNumber(value: minimumVideoBitrate)
            encoding.maxBitrateBps = NSNumber(value: maximumVideoBitrate)
        }
        sender.parameters = parameters
    }
}
