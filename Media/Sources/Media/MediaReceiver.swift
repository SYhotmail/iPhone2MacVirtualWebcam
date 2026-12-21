import AVFAudio
import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC
import Transport

/// The Mac side: answers a sender's offer and hands out the decoded video frames and audio.
///
/// Signaling travels as `ControlMessage`s: hand messages from the sender to `handle(_:)` and send
/// what `onSignal` produces. Each offer replaces the current session; `handle(_:)` and `stop()`
/// take effect in the order they are called. Nothing is played on the Mac's speakers.
public actor MediaReceiver {
    private enum Command: Sendable {
        case handle(ControlMessage)
        case stop
    }

    private let queue = DispatchSerialQueue(label: "media.receiver")
    private let commands: AsyncStream<Command>.Continuation
    private let factory: LKRTCPeerConnectionFactory
    private let onSignal: @Sendable (ControlMessage) -> Void
    private let onStateChanged: @Sendable (MediaSessionState) -> Void
    private let renderers: PeerSession.Renderers
    private var session: PeerSession?

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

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
        renderers = PeerSession.Renderers(video: VideoSink(onFrame: onFrame), audio: AudioSink(onAudio: onAudio))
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
        if let session {
            Task { await session.close() }
        }
    }

    /// Handles the sender's offer and ICE candidates.
    public nonisolated func handle(_ message: ControlMessage) {
        commands.yield(.handle(message))
    }

    public nonisolated func stop() {
        commands.yield(.stop)
    }

    // MARK: - Commands, one at a time

    private func perform(_ command: Command) async {
        switch command {
        case .handle(.offer(let sdp)):
            await closeSession()
            onStateChanged(.connecting)
            guard let session = PeerSession(
                factory: factory,
                queue: queue,
                renderers: renderers,
                onSignal: onSignal,
                // Old sessions are closed first, and closed sessions report nothing.
                onState: onStateChanged
            ) else {
                return onStateChanged(.failed)
            }
            self.session = session
            await session.answer(sdp)
        case .handle(.candidate(let candidate)):
            await session?.addRemoteCandidate(candidate)
        case .handle(.answer), .handle(.ping):
            break
        case .stop:
            await closeSession()
            onStateChanged(.idle)
        }
    }

    private func closeSession() async {
        await session?.close()
        session = nil
    }
}

private final class VideoSink: NSObject, LKRTCVideoRenderer, Sendable {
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

private final class AudioSink: NSObject, LKRTCAudioRenderer, Sendable {
    private let onAudio: @Sendable (AVAudioPCMBuffer) -> Void

    init(onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.onAudio = onAudio
    }

    func render(pcmBuffer: AVAudioPCMBuffer) {
        onAudio(pcmBuffer)
    }
}
