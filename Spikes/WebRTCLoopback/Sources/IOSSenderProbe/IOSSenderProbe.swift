// Compile-only probe for the iOS sender (Phase 0). Not run; device checks are manual.
#if os(iOS)
import AVFoundation
import LiveKitWebRTC

/// The session setup CameraPIPManager uses today, applied through RTCAudioSession so
/// WebRTC's audio unit and the PiP keep-alive agree on one configuration.
public func configureSharedAudioSession(active: Bool) throws {
    let session = LKRTCAudioSession.sharedInstance()
    session.lockForConfiguration()
    defer { session.unlockForConfiguration() }
    try session.setCategory(.playAndRecord, mode: .videoChat, options: [.mixWithOthers, .defaultToSpeaker])
    try session.setActive(active)
}

/// Sender factory: AVAudioEngine-based ADM with Apple voice processing (AEC/NS/AGC) on.
public func makeSenderFactory() -> LKRTCPeerConnectionFactory {
    LKRTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine, bypassVoiceProcessing: false,
                               encoderFactory: LKRTCDefaultVideoEncoderFactory(),
                               decoderFactory: LKRTCDefaultVideoDecoderFactory(), audioProcessingModule: nil)
}

/// CaptureSessionManager keeps owning AVCaptureSession; each frame is pushed into the source.
public final class CaptureBridge {
    public let source: LKRTCVideoSource
    private let capturer: LKRTCVideoCapturer

    public init(factory: LKRTCPeerConnectionFactory) {
        source = factory.videoSource()
        capturer = LKRTCVideoCapturer(delegate: source)
    }

    public func push(_ sampleBuffer: CMSampleBuffer, rotation: LKRTCVideoRotation) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ns = Int64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * 1_000_000_000)
        source.capturer(capturer, didCapture: LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: pixelBuffer),
                                                              rotation: rotation, timeStampNs: ns))
    }
}
#endif
