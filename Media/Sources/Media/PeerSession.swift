import Foundation
@preconcurrency import LiveKitWebRTC
import Transport

/// Connection state reported by `MediaSender` and `MediaReceiver`.
public enum MediaSessionState: Sendable, Equatable {
    case idle
    case connecting
    case connected
    /// ICE failed or never connected; start a new session.
    case failed
}

/// One WebRTC peer connection plus the signaling bookkeeping both sides share: it forwards
/// local ICE candidates as `ControlMessage`s and holds remote ones until the remote description
/// is set. Everything runs on `queue`; callbacks from WebRTC hop onto it, and nothing is
/// reported after `close()`.
final class PeerSession: NSObject, LKRTCPeerConnectionDelegate, @unchecked Sendable {
    private(set) var connection: LKRTCPeerConnection!
    private let queue: DispatchQueue
    private let onSignal: @Sendable (ControlMessage) -> Void
    private let onState: @Sendable (MediaSessionState) -> Void
    private let onTransceiver: (@Sendable (LKRTCRtpTransceiver) -> Void)?
    // Confined to `queue`.
    private var pendingCandidates = [LKRTCIceCandidate]()
    private var hasRemoteDescription = false
    private var isClosed = false
    private var connectTimeout: DispatchWorkItem?

    init?(
        factory: LKRTCPeerConnectionFactory,
        queue: DispatchQueue,
        onSignal: @escaping @Sendable (ControlMessage) -> Void,
        onState: @escaping @Sendable (MediaSessionState) -> Void,
        onTransceiver: (@Sendable (LKRTCRtpTransceiver) -> Void)? = nil
    ) {
        self.queue = queue
        self.onSignal = onSignal
        self.onState = onState
        self.onTransceiver = onTransceiver
        super.init()
        guard let connection = factory.peerConnection(
            with: MediaConfiguration.makeRTCConfiguration(),
            constraints: MediaConfiguration.constraints,
            delegate: self
        ) else {
            return nil
        }
        self.connection = connection
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !isClosed, connection.connectionState != .connected else { return }
            onState(.failed)
        }
        connectTimeout = timeout
        queue.asyncAfter(deadline: .now() + MediaConfiguration.connectTimeout, execute: timeout)
    }

    /// Must be called on `queue`.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        connectTimeout?.cancel()
        pendingCandidates.removeAll()
        connection.close()
    }

    /// Sender: creates and applies the offer. Must be called on `queue`; `completion` runs on it
    /// with the SDP to send, unless the session closed.
    func createOffer(completion: @escaping @Sendable (String) -> Void) {
        connection.offer(for: MediaConfiguration.constraints) { description, error in
            self.onQueue {
                guard let description else { return self.fail("create the offer", error) }
                self.setLocalDescription(description) { completion(description.sdp) }
            }
        }
    }

    /// Receiver: applies the offer, then creates and applies the answer. Must be called on
    /// `queue`; `completion` runs on it with the SDP to send, unless the session closed.
    func acceptOffer(_ sdp: String, completion: @escaping @Sendable (String) -> Void) {
        setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: sdp)) {
            self.connection.answer(for: MediaConfiguration.constraints) { description, error in
                self.onQueue {
                    guard let description else { return self.fail("create the answer", error) }
                    self.setLocalDescription(description) { completion(description.sdp) }
                }
            }
        }
    }

    /// Sender: applies the receiver's answer. Must be called on `queue`.
    func acceptAnswer(_ sdp: String, completion: @escaping @Sendable () -> Void) {
        setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: sdp), completion: completion)
    }

    private func setLocalDescription(_ description: LKRTCSessionDescription, completion: @escaping @Sendable () -> Void) {
        connection.setLocalDescription(description) { error in
            self.onQueue {
                guard error == nil else { return self.fail("set local description", error) }
                completion()
            }
        }
    }

    /// Applies held candidates once the description is set.
    private func setRemoteDescription(_ description: LKRTCSessionDescription, completion: @escaping @Sendable () -> Void) {
        connection.setRemoteDescription(description) { error in
            self.onQueue {
                guard error == nil else { return self.fail("set remote description", error) }
                self.hasRemoteDescription = true
                self.pendingCandidates.forEach(self.addToConnection)
                self.pendingCandidates.removeAll()
                completion()
            }
        }
    }

    /// Must be called on `queue`.
    func addRemoteCandidate(_ candidate: ControlMessage.IceCandidate) {
        let iceCandidate = LKRTCIceCandidate(sdp: candidate.sdp, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid)
        if hasRemoteDescription {
            addToConnection(iceCandidate)
        } else {
            pendingCandidates.append(iceCandidate)
        }
    }

    /// Runs `body` on `queue` unless the session closed in the meantime.
    func onQueue(_ body: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self, !isClosed else { return }
            body()
        }
    }

    func fail(_ step: String, _ error: Error?) {
        debugPrint("❌ WebRTC failed to \(step):", error.map { "\($0)" } ?? "unknown error")
        onState(.failed)
    }

    private func addToConnection(_ candidate: LKRTCIceCandidate) {
        connection.add(candidate) { error in
            if let error {
                debugPrint("⚠️ Ignoring ICE candidate:", error)
            }
        }
    }

    // MARK: - LKRTCPeerConnectionDelegate (called on WebRTC's signaling thread)

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        let message = ControlMessage.candidate(.init(sdp: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex))
        onQueue { [onSignal] in onSignal(message) }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        onQueue { [weak self] in
            guard let self else { return }
            switch newState {
            case .connected:
                connectTimeout?.cancel()
                onState(.connected)
            case .failed:
                onState(.failed)
            case .new, .connecting, .disconnected:
                // `disconnected` can recover; ICE turns it into `failed` if it doesn't.
                onState(.connecting)
            case .closed:
                break
            @unknown default:
                break
            }
        }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didStartReceivingOn transceiver: LKRTCRtpTransceiver) {
        onQueue { [onTransceiver] in onTransceiver?(transceiver) }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}
}
