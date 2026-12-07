import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC
import Transport

/// The phone side: sends camera frames and microphone audio over WebRTC and makes the offer.
///
/// Signaling travels as `ControlMessage`s: hand messages from the receiver to `handle(_:)` and
/// send what `onSignal` produces. Each `start()` begins a new session; frames pushed while no
/// session is connected are dropped by WebRTC.
public final class MediaSender: @unchecked Sendable {
    private let queue = DispatchQueue(label: "media.sender")
    private let factory: LKRTCPeerConnectionFactory
    private let videoSource: LKRTCVideoSource
    private let capturer: LKRTCVideoCapturer
    private let videoTrack: LKRTCVideoTrack
    private let audioTrack: LKRTCAudioTrack
    private let audioEngine: SenderAudioEngine
    private let onSignal: @Sendable (ControlMessage) -> Void
    private let onStateChanged: @Sendable (MediaSessionState) -> Void
    // Confined to `queue`.
    private var session: PeerSession?
    private var videoTransceiver: LKRTCRtpTransceiver?

    public convenience init(
        onSignal: @escaping @Sendable (ControlMessage) -> Void,
        onStateChanged: @escaping @Sendable (MediaSessionState) -> Void
    ) {
        self.init(testTone: nil, onSignal: onSignal, onStateChanged: onStateChanged)
    }

    /// With `testTone` (Hz) a sine replaces the microphone, for tests.
    init(
        testTone: Double?,
        onSignal: @escaping @Sendable (ControlMessage) -> Void,
        onStateChanged: @escaping @Sendable (MediaSessionState) -> Void
    ) {
        factory = MediaConfiguration.makeFactory(playsAudio: true)
        audioEngine = SenderAudioEngine(testTone: testTone)
        audioEngine.attach(to: factory)
        videoSource = factory.videoSource()
        capturer = LKRTCVideoCapturer(delegate: videoSource)
        videoTrack = factory.videoTrack(with: videoSource, trackId: MediaConfiguration.videoTrackID)
        audioTrack = factory.audioTrack(with: factory.audioSource(with: MediaConfiguration.constraints), trackId: MediaConfiguration.audioTrackID)
        self.onSignal = onSignal
        self.onStateChanged = onStateChanged
    }

    /// Mutes the microphone: the audio track keeps running but sends silence.
    public var isMicrophoneMuted: Bool {
        get { !audioTrack.isEnabled }
        set { audioTrack.isEnabled = !newValue }
    }

    /// Ends any current session and offers a new one. With `sendsAudio` false (no microphone
    /// permission) the offer has video only.
    public func start(sendsAudio: Bool = true) {
        queue.async { [self] in
            closeSession()
            onStateChanged(.connecting)
            let session = PeerSession(
                factory: factory,
                queue: queue,
                onSignal: onSignal,
                // Old sessions are closed first, and closed sessions report nothing.
                onState: onStateChanged
            )
            guard let session else {
                onStateChanged(.failed)
                return
            }
            self.session = session
            offer(on: session, sendsAudio: sendsAudio)
        }
    }

    public func stop() {
        queue.async { [self] in
            closeSession()
            onStateChanged(.idle)
        }
    }

    /// Handles the receiver's answer and ICE candidates.
    public func handle(_ message: ControlMessage) {
        queue.async { [self] in
            guard let session else { return }
            switch message {
            case .answer(let sdp):
                session.acceptAnswer(sdp) { [weak self] in
                    guard let self, let transceiver = videoTransceiver else { return }
                    MediaConfiguration.applyVideoSenderParameters(to: transceiver.sender)
                }
            case .candidate(let candidate):
                session.addRemoteCandidate(candidate)
            case .offer, .ping:
                break
            }
        }
    }

    /// Sends one camera frame. Call from the capture queue; the buffer is already upright and
    /// mirrored as it should appear on the Mac.
    public func push(_ pixelBuffer: CVPixelBuffer, timestampNs: Int64) {
        let frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: pixelBuffer), rotation: ._0, timeStampNs: timestampNs)
        videoSource.capturer(capturer, didCapture: frame)
    }

    /// The current session's video sender: its configured bitrate cap and RTP bytes sent so far
    /// (payload and headers, retransmissions included). For tests and diagnostics.
    func videoSenderStatistics() async -> (maximumBitrate: Int?, bytesSent: Int)? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let session, let sender = videoTransceiver?.sender else {
                    return continuation.resume(returning: nil)
                }
                let maximumBitrate = sender.parameters.encodings.first?.maxBitrateBps?.intValue
                session.connection.statistics { report in
                    let bytes = report.statistics.values
                        .filter { $0.type == "outbound-rtp" && ($0.values["kind"] as? String) == "video" }
                        .reduce(0) { total, stats in
                            total + ["bytesSent", "headerBytesSent"].reduce(0) { $0 + ((stats.values[$1] as? NSNumber)?.intValue ?? 0) }
                        }
                    continuation.resume(returning: (maximumBitrate, bytes))
                }
            }
        }
    }

    // MARK: - Queue-confined

    private func offer(on session: PeerSession, sendsAudio: Bool) {
        let sendOnly = LKRTCRtpTransceiverInit()
        sendOnly.direction = .sendOnly
        guard let transceiver = session.connection.addTransceiver(with: videoTrack, init: sendOnly) else {
            session.fail("add the video track", nil)
            return
        }
        MediaConfiguration.preferH264(on: transceiver, factory: factory)
        videoTransceiver = transceiver
        if sendsAudio, session.connection.addTransceiver(with: audioTrack, init: sendOnly) == nil {
            session.fail("add the audio track", nil)
            return
        }

        session.createOffer { [onSignal] sdp in
            onSignal(.offer(sdp: sdp))
        }
    }

    private func closeSession() {
        session?.close()
        session = nil
        videoTransceiver = nil
    }
}
