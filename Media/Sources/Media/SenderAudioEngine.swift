import AVFAudio
import Foundation
@preconcurrency import LiveKitWebRTC
import Synchronization

/// Wires the sender's microphone into WebRTC's audio engine (the `.audioEngine` audio device module).
///
/// The audio device module doesn't manage `AVAudioSession`, so on iOS this owns it: it sets
/// `.playAndRecord`/`.videoChat` and activates the session just before the engine starts recording,
/// and deactivates it when the engine is disabled. With `testTone` the engine renders offline and a
/// sine tone replaces the microphone (tests on a Mac without microphone access).
final class SenderAudioEngine: NSObject, LKRTCAudioDeviceModuleDelegate, Sendable {
    private let testTone: Double?
    /// The test tone, while the engine is configured.
    private let toneNode = Mutex<AVAudioSourceNode?>(nil)

    init(testTone: Double?) {
        self.testTone = testTone
    }

    /// Takes over the factory's audio device module; the module only keeps a weak reference.
    func attach(to factory: LKRTCPeerConnectionFactory) {
        let module = factory.audioDeviceModule
        module.observer = self
        if testTone != nil {
            _ = module.setManualRenderingMode(true)
        }
    }

    // MARK: - LKRTCAudioDeviceModuleDelegate (WebRTC's audio thread)

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, willEnableEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        guard isRecordingEnabled else { return 0 }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .videoChat, options: [.mixWithOthers, .defaultToSpeaker])
            try session.setActive(true)
        } catch {
            debugPrint("❌ Couldn't activate the audio session:", error)
            return -1
        }
        #endif
        return 0
    }

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didDisableEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            debugPrint("⚠️ Couldn't deactivate the audio session:", error)
        }
        #endif
        return 0
    }

    /// `source` is the microphone, or nil in manual rendering mode (the test tone takes its place).
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, engine: AVAudioEngine, configureInputFromSource source: AVAudioNode?,
                           toDestination destination: AVAudioNode, format: AVAudioFormat, context: [AnyHashable: Any]) -> Int {
        if let source {
            engine.connect(source, to: destination, format: format)
        } else if let testTone {
            let node = Self.makeTone(frequency: testTone, format: format)
            engine.attach(node)
            engine.connect(node, to: destination, format: format)
            toneNode.withLock { $0 = node }
        }
        return 0
    }

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, engine: AVAudioEngine, configureOutputFromSource source: AVAudioNode,
                           toDestination destination: AVAudioNode?, format: AVAudioFormat, context: [AnyHashable: Any]) -> Int {
        if let destination {
            engine.connect(source, to: destination, format: format)
        }
        return 0
    }

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, willReleaseEngine engine: AVAudioEngine) -> Int {
        if let node = toneNode.withLock({ $0.take() }) {
            engine.detach(node)
        }
        return 0
    }

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didReceiveSpeechActivityEvent event: LKRTCSpeechActivityEvent) {}
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didCreateEngine engine: AVAudioEngine) -> Int { 0 }
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, willStartEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int { 0 }
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didStopEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int { 0 }
    func audioDeviceModuleDidUpdateDevices(_ module: LKRTCAudioDeviceModule) {}

    /// A sine at amplitude 0.3, in whatever sample format the engine asks for.
    private static func makeTone(frequency: Double, format: AVAudioFormat) -> AVAudioSourceNode {
        var phase = 0.0
        let step = 2 * Double.pi * frequency / format.sampleRate
        let isInt16 = format.commonFormat == .pcmFormatInt16
        return AVAudioSourceNode(format: format) { _, _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            for frame in 0..<Int(frameCount) {
                let sample = Float(sin(phase) * 0.3)
                phase += step
                for buffer in buffers {
                    if isInt16 {
                        buffer.mData!.assumingMemoryBound(to: Int16.self)[frame] = Int16(sample * Float(Int16.max))
                    } else {
                        buffer.mData!.assumingMemoryBound(to: Float.self)[frame] = sample
                    }
                }
            }
            return noErr
        }
    }
}

extension AVAudioPCMBuffer {
    /// The largest absolute sample, 0...1, across channels (Float or Int16 buffers).
    public var peakLevel: Float {
        let frames = Int(frameLength)
        var peak: Float = 0
        for channel in 0..<Int(format.channelCount) {
            if let samples = floatChannelData?[channel] {
                for index in 0..<frames { peak = max(peak, abs(samples[index])) }
            } else if let samples = int16ChannelData?[channel] {
                for index in 0..<frames { peak = max(peak, abs(Float(samples[index]) / Float(Int16.max))) }
            }
        }
        return min(peak, 1)
    }
}
