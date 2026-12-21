import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC
import Synchronization
import Transport

/// The phone side: sends camera frames and microphone audio over WebRTC and makes the offer.
///
/// Signaling travels as `ControlMessage`s: hand messages from the receiver to `handle(_:)` and
/// send what `onSignal` produces. Each `start()` begins a new session; frames pushed while no
/// session is connected are dropped by WebRTC. `start()`, `stop()`, `handle(_:)` and muting take
/// effect in the order they are called.
public actor MediaSender {
    private enum Command: Sendable {
        case start(sendsAudio: Bool)
        case stop
        case handle(ControlMessage)
        case setMicrophoneMuted(Bool)
    }

    /// The video source's ObjC wrapper and its capturer, used from the capture queue.
    private struct Camera {
        let source: LKRTCVideoSource
        let capturer: LKRTCVideoCapturer
    }

    private let queue = DispatchSerialQueue(label: "media.sender")
    private let commands: AsyncStream<Command>.Continuation
    private let camera: Mutex<Camera>
    private let microphoneMuted = Mutex(false)
    private let onSignal: @Sendable (ControlMessage) -> Void
    private let onStateChanged: @Sendable (MediaSessionState) -> Void
    private let factory: LKRTCPeerConnectionFactory
    private let audioEngine: SenderAudioEngine
    private let videoTrack: LKRTCVideoTrack
    private let audioTrack: LKRTCAudioTrack
    private var session: PeerSession?

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    public init(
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
        let factory = MediaConfiguration.makeFactory(playsAudio: true)
        let audioEngine = SenderAudioEngine(testTone: testTone)
        audioEngine.attach(to: factory)
        let videoSource = factory.videoSource()
        self.factory = factory
        self.audioEngine = audioEngine
        camera = Mutex(Camera(source: videoSource, capturer: LKRTCVideoCapturer(delegate: videoSource)))
        videoTrack = factory.videoTrack(with: videoSource, trackId: MediaConfiguration.videoTrackID)
        audioTrack = factory.audioTrack(with: factory.audioSource(with: MediaConfiguration.constraints), trackId: MediaConfiguration.audioTrackID)
        self.onSignal = onSignal
        self.onStateChanged = onStateChanged
        let (stream, commands) = AsyncStream.makeStream(of: Command.self)
        self.commands = commands
        Task { [weak self] in
            for await command in stream {
                await self?.perform(command)
            }
        }
    }

    deinit {
        commands.finish()
        // The last command already closed the session, or nothing will: close it here.
        if let session {
            Task { await session.close() }
        }
    }

    /// Mutes the microphone: the audio track keeps running but sends silence.
    public nonisolated var isMicrophoneMuted: Bool {
        get { microphoneMuted.withLock { $0 } }
        set {
            microphoneMuted.withLock { $0 = newValue }
            commands.yield(.setMicrophoneMuted(newValue))
        }
    }

    /// Ends any current session and offers a new one. With `sendsAudio` false (no microphone
    /// permission) the offer has video only.
    public nonisolated func start(sendsAudio: Bool = true) {
        commands.yield(.start(sendsAudio: sendsAudio))
    }

    public nonisolated func stop() {
        commands.yield(.stop)
    }

    /// Handles the receiver's answer and ICE candidates.
    public nonisolated func handle(_ message: ControlMessage) {
        commands.yield(.handle(message))
    }

    /// Sends one camera frame. Call from the capture queue; the buffer is already upright and
    /// mirrored as it should appear on the Mac.
    public nonisolated func push(_ pixelBuffer: CVPixelBuffer, timestampNs: Int64) {
        camera.withLock { camera in
            let frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: pixelBuffer), rotation: ._0, timeStampNs: timestampNs)
            camera.source.capturer(camera.capturer, didCapture: frame)
        }
    }

    /// The current session's video sender: its configured bitrate cap and RTP bytes sent so far
    /// (payload and headers, retransmissions included). For tests and diagnostics.
    func videoSenderStatistics() async -> (maximumBitrate: Int?, bytesSent: Int)? {
        await session?.videoSenderStatistics()
    }

    // MARK: - Commands, one at a time

    private func perform(_ command: Command) async {
        switch command {
        case .start(let sendsAudio):
            await closeSession()
            onStateChanged(.connecting)
            guard let session = PeerSession(
                factory: factory,
                queue: queue,
                onSignal: onSignal,
                // Old sessions are closed first, and closed sessions report nothing.
                onState: onStateChanged
            ) else {
                return onStateChanged(.failed)
            }
            self.session = session
            await session.offer(.init(video: videoTrack, audio: sendsAudio ? audioTrack : nil, factory: factory))
        case .stop:
            await closeSession()
            onStateChanged(.idle)
        case .handle(.answer(let sdp)):
            await session?.acceptAnswer(sdp)
        case .handle(.candidate(let candidate)):
            await session?.addRemoteCandidate(candidate)
        case .handle(.offer), .handle(.ping):
            break
        case .setMicrophoneMuted(let muted):
            audioTrack.isEnabled = !muted
        }
    }

    private func closeSession() async {
        await session?.close()
        session = nil
    }
}
