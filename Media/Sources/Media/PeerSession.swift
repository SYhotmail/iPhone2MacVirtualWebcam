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
/// is set. Nothing is reported after `close()`.
///
/// It runs on its owner's queue. WebRTC's delegate callbacks reach it in order through
/// `PeerConnectionObserver`'s event stream.
actor PeerSession {
    /// Tracks of the sender's offer. The video sender gets its bitrate range once the answer is set.
    struct Outgoing {
        let video: LKRTCVideoTrack
        let audio: LKRTCAudioTrack?
        let factory: LKRTCPeerConnectionFactory
    }

    /// Where the receiver's decoded media goes. Attached to the remote tracks as they start.
    struct Renderers: Sendable {
        let video: any LKRTCVideoRenderer & Sendable
        let audio: any LKRTCAudioRenderer & Sendable
    }

    private let queue: DispatchSerialQueue
    private let connection: LKRTCPeerConnection
    /// The connection only keeps a weak reference to its delegate.
    private let observer: PeerConnectionObserver
    private let events: AsyncStream<PeerConnectionObserver.Event>.Continuation
    private let onSignal: @Sendable (ControlMessage) -> Void
    private let onState: @Sendable (MediaSessionState) -> Void
    private let renderers: Renderers?
    private var pendingCandidates = [LKRTCIceCandidate]()
    private var hasRemoteDescription = false
    private var isClosed = false
    private var connectTimeout: Task<Void, Never>?
    private var videoTransceiver: LKRTCRtpTransceiver?
    /// The ObjC track wrappers remove their renderers when they are deallocated, so they must be kept.
    private var videoTrack: LKRTCVideoTrack?
    private var audioTrack: LKRTCAudioTrack?

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Call `start()` next. Returns nil if WebRTC can't create the connection.
    init?(
        factory: LKRTCPeerConnectionFactory,
        queue: DispatchSerialQueue,
        renderers: Renderers? = nil,
        onSignal: @escaping @Sendable (ControlMessage) -> Void,
        onState: @escaping @Sendable (MediaSessionState) -> Void
    ) {
        let (stream, events) = AsyncStream.makeStream(of: PeerConnectionObserver.Event.self)
        let observer = PeerConnectionObserver(events: events)
        guard let connection = factory.peerConnection(
            with: MediaConfiguration.makeRTCConfiguration(),
            constraints: MediaConfiguration.constraints,
            delegate: observer
        ) else {
            return nil
        }
        self.queue = queue
        self.connection = connection
        self.observer = observer
        self.events = events
        self.renderers = renderers
        self.onSignal = onSignal
        self.onState = onState
        Task { await self.run(stream) }
    }

    /// Handles WebRTC's events until `close()`, then releases the session.
    private func run(_ stream: AsyncStream<PeerConnectionObserver.Event>) async {
        connectTimeout = Task {
            try? await Task.sleep(for: .seconds(MediaConfiguration.connectTimeout))
            guard !Task.isCancelled, !isClosed, connection.connectionState != .connected else { return }
            onState(.failed)
        }
        for await event in stream where !isClosed {
            handle(event)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        connectTimeout?.cancel()
        events.finish()
        pendingCandidates.removeAll()
        if let videoTrack, let renderer = renderers?.video { videoTrack.remove(renderer) }
        if let audioTrack, let renderer = renderers?.audio { audioTrack.remove(renderer) }
        videoTrack = nil
        audioTrack = nil
        videoTransceiver = nil
        connection.close()
    }

    /// Sender: adds the send-only tracks, then creates and applies the offer and signals it.
    func offer(_ outgoing: Outgoing) async {
        let sendOnly = LKRTCRtpTransceiverInit()
        sendOnly.direction = .sendOnly
        guard let transceiver = connection.addTransceiver(with: outgoing.video, init: sendOnly) else {
            return fail("add the video track", nil)
        }
        MediaConfiguration.preferH264(on: transceiver, factory: outgoing.factory)
        videoTransceiver = transceiver
        if let audio = outgoing.audio, connection.addTransceiver(with: audio, init: sendOnly) == nil {
            return fail("add the audio track", nil)
        }
        do {
            let description = try await connection.offer(for: MediaConfiguration.constraints)
            guard !isClosed else { return }
            try await setLocalDescription(description)
            onSignal(.offer(sdp: description.sdp))
        } catch {
            fail("create the offer", error)
        }
    }

    /// Receiver: applies the offer, then creates and applies the answer and signals it.
    func answer(_ offerSDP: String) async {
        do {
            try await setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: offerSDP))
            guard !isClosed else { return }
            let description = try await connection.answer(for: MediaConfiguration.constraints)
            guard !isClosed else { return }
            try await setLocalDescription(description)
            onSignal(.answer(sdp: description.sdp))
        } catch {
            fail("create the answer", error)
        }
    }

    /// Sender: applies the receiver's answer, then the video sender's bitrate range (WebRTC
    /// ignores it before negotiation).
    func acceptAnswer(_ sdp: String) async {
        do {
            try await setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: sdp))
            guard !isClosed, let videoTransceiver else { return }
            MediaConfiguration.applyVideoSenderParameters(to: videoTransceiver.sender)
        } catch {
            fail("set remote description", error)
        }
    }

    func addRemoteCandidate(_ candidate: ControlMessage.IceCandidate) async {
        guard !isClosed else { return }
        let iceCandidate = LKRTCIceCandidate(sdp: candidate.sdp, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid)
        if hasRemoteDescription {
            await addToConnection(iceCandidate)
        } else {
            pendingCandidates.append(iceCandidate)
        }
    }

    /// The video sender's configured bitrate cap and RTP bytes sent so far (payload and headers,
    /// retransmissions included).
    func videoSenderStatistics() async -> (maximumBitrate: Int?, bytesSent: Int)? {
        guard !isClosed, let sender = videoTransceiver?.sender else { return nil }
        let maximumBitrate = sender.parameters.encodings.first?.maxBitrateBps?.intValue
        let report = await connection.statistics()
        let bytes = report.statistics.values
            .filter { $0.type == "outbound-rtp" && ($0.values["kind"] as? String) == "video" }
            .reduce(0) { total, stats in
                total + ["bytesSent", "headerBytesSent"].reduce(0) { $0 + ((stats.values[$1] as? NSNumber)?.intValue ?? 0) }
            }
        return (maximumBitrate, bytes)
    }

    // MARK: - Private

    private func setLocalDescription(_ description: LKRTCSessionDescription) async throws {
        try await connection.setLocalDescription(description)
    }

    /// Applies held candidates once the description is set.
    private func setRemoteDescription(_ description: LKRTCSessionDescription) async throws {
        try await connection.setRemoteDescription(description)
        guard !isClosed else { return }
        hasRemoteDescription = true
        let candidates = pendingCandidates
        pendingCandidates.removeAll()
        for candidate in candidates {
            await addToConnection(candidate)
        }
    }

    private func addToConnection(_ candidate: LKRTCIceCandidate) async {
        do {
            try await connection.add(candidate)
        } catch {
            debugPrint("⚠️ Ignoring ICE candidate:", error)
        }
    }

    private func fail(_ step: String, _ error: Error?) {
        guard !isClosed else { return }
        debugPrint("❌ WebRTC failed to \(step):", error.map { "\($0)" } ?? "unknown error")
        onState(.failed)
    }

    private func handle(_ event: PeerConnectionObserver.Event) {
        switch event {
        case .candidate(let candidate):
            onSignal(.candidate(candidate))
        case .state(.connected):
            connectTimeout?.cancel()
            onState(.connected)
        case .state(.failed):
            onState(.failed)
        case .state(.new), .state(.connecting), .state(.disconnected):
            // `disconnected` can recover; ICE turns it into `failed` if it doesn't.
            onState(.connecting)
        case .state:
            break
        case .startedReceiving(let transceiver):
            attach(transceiver.receiver.track)
        }
    }

    private func attach(_ track: LKRTCMediaStreamTrack?) {
        guard let renderers else { return }
        switch track {
        case let track as LKRTCVideoTrack:
            videoTrack?.remove(renderers.video)
            track.add(renderers.video)
            videoTrack = track
        case let track as LKRTCAudioTrack:
            audioTrack?.remove(renderers.audio)
            track.add(renderers.audio)
            audioTrack = track
        default:
            break
        }
    }
}

/// The peer connection's delegate. WebRTC calls it on its signaling thread; it passes the
/// events on, in order, to the session's stream.
final class PeerConnectionObserver: NSObject, LKRTCPeerConnectionDelegate, Sendable {
    enum Event: Sendable {
        case candidate(ControlMessage.IceCandidate)
        case state(LKRTCPeerConnectionState)
        /// The transceiver's ObjC wrapper is only read on the session's queue; WebRTC proxies
        /// its methods to its own threads.
        case startedReceiving(LKRTCRtpTransceiver)
    }

    private let events: AsyncStream<Event>.Continuation

    init(events: AsyncStream<Event>.Continuation) {
        self.events = events
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        events.yield(.candidate(.init(sdp: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex)))
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        events.yield(.state(newState))
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didStartReceivingOn transceiver: LKRTCRtpTransceiver) {
        events.yield(.startedReceiving(transceiver))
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
