import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC
import Transport

/// The Mac side: answers a sender's offer and hands out the decoded video frames.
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
    // Confined to `queue`.
    private var session: PeerSession?
    /// The ObjC track wrapper removes its renderers when it is deallocated, so it must be kept.
    private var videoTrack: LKRTCVideoTrack?

    /// `onFrame` is called on WebRTC's decoding thread with an NV12 (`420f`) IOSurface-backed buffer.
    public init(
        onSignal: @escaping @Sendable (ControlMessage) -> Void,
        onStateChanged: @escaping @Sendable (MediaSessionState) -> Void,
        onFrame: @escaping @Sendable (CVPixelBuffer) -> Void
    ) {
        factory = MediaConfiguration.makeFactory(playsAudio: false)
        self.onSignal = onSignal
        self.onStateChanged = onStateChanged
        videoSink = VideoSink(onFrame: onFrame)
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
        guard let track = transceiver.receiver.track as? LKRTCVideoTrack else { return }
        videoTrack?.remove(videoSink)
        track.add(videoSink)
        videoTrack = track
    }

    private func closeSession() {
        videoTrack?.remove(videoSink)
        videoTrack = nil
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
