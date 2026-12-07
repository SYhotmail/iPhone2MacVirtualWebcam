import AVFAudio
import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC
import Transport

/// The Mac side: answers a sender's offer and hands out the decoded video frames and audio.
///
/// Signaling travels as `ControlMessage`s: hand messages from the sender to `handle(_:)` and send
/// what `onSignal` produces. Each offer replaces the current session. Nothing is played on the
/// Mac's speakers.
public final class MediaReceiver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "media.receiver")
    private let factory: LKRTCPeerConnectionFactory
    private let onSignal: @Sendable (ControlMessage) -> Void
    private let onStateChanged: @Sendable (MediaSessionState) -> Void
    private let videoSink: VideoSink
    private let audioSink: AudioSink
    // Confined to `queue`.
    private var session: PeerSession?
    /// The ObjC track wrappers remove their renderers when they are deallocated, so they must be kept.
    private var videoTrack: LKRTCVideoTrack?
    private var audioTrack: LKRTCAudioTrack?

    /// `onFrame` is called on WebRTC's decoding thread with an NV12 (`420f`) IOSurface-backed buffer.
    /// `onAudio` is called on WebRTC's audio thread with 10 ms of decoded PCM (48 kHz mono Int16).
    public init(
        onSignal: @escaping @Sendable (ControlMessage) -> Void,
        onStateChanged: @escaping @Sendable (MediaSessionState) -> Void,
        onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
        onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void = { _ in }
    ) {
        factory = MediaConfiguration.makeFactory(playsAudio: false)
        self.onSignal = onSignal
        self.onStateChanged = onStateChanged
        videoSink = VideoSink(onFrame: onFrame)
        audioSink = AudioSink(onAudio: onAudio)
    }

    /// Handles the sender's offer and ICE candidates.
    public func handle(_ message: ControlMessage) {
        queue.async { [self] in
            switch message {
            case .offer(let sdp):
                answer(sdp)
            case .candidate(let candidate):
                session?.addRemoteCandidate(candidate)
            case .answer, .ping:
                break
            }
        }
    }

    public func stop() {
        queue.async { [self] in
            closeSession()
            onStateChanged(.idle)
        }
    }

    // MARK: - Queue-confined

    private func answer(_ offerSDP: String) {
        closeSession()
        onStateChanged(.connecting)
        let session = PeerSession(
            factory: factory,
            queue: queue,
            onSignal: onSignal,
            // Old sessions are closed first, and closed sessions report nothing.
            onState: onStateChanged,
            onTransceiver: { [weak self] transceiver in self?.attach(transceiver) }
        )
        guard let session else {
            onStateChanged(.failed)
            return
        }
        self.session = session

        session.acceptOffer(offerSDP) { [onSignal] sdp in
            onSignal(.answer(sdp: sdp))
        }
    }

    private func attach(_ transceiver: LKRTCRtpTransceiver) {
        switch transceiver.receiver.track {
        case let track as LKRTCVideoTrack:
            videoTrack?.remove(videoSink)
            track.add(videoSink)
            videoTrack = track
        case let track as LKRTCAudioTrack:
            audioTrack?.remove(audioSink)
            track.add(audioSink)
            audioTrack = track
        default:
            break
        }
    }

    private func closeSession() {
        videoTrack?.remove(videoSink)
        videoTrack = nil
        audioTrack?.remove(audioSink)
        audioTrack = nil
        session?.close()
        session = nil
    }
}

private final class VideoSink: NSObject, LKRTCVideoRenderer, @unchecked Sendable {
    private let onFrame: @Sendable (CVPixelBuffer) -> Void

    init(onFrame: @escaping @Sendable (CVPixelBuffer) -> Void) {
        self.onFrame = onFrame
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: LKRTCVideoFrame?) {
        // VideoToolbox-decoded frames are always CVPixelBuffer-backed.
        guard let buffer = frame?.buffer as? LKRTCCVPixelBuffer else { return }
        onFrame(buffer.pixelBuffer)
    }
}

private final class AudioSink: NSObject, LKRTCAudioRenderer, @unchecked Sendable {
    private let onAudio: @Sendable (AVAudioPCMBuffer) -> Void

    init(onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.onAudio = onAudio
    }

    func render(pcmBuffer: AVAudioPCMBuffer) {
        onAudio(pcmBuffer)
    }
}
