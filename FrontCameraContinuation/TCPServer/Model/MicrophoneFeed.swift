//
//  MicrophoneFeed.swift
//  Cam2Mac
//

@preconcurrency import AVFAudio
import AudioToolbox
import CoreAudio
import os

/// Plays the phone's microphone into the Cam2Mac Microphone driver (`AudioDriver/`), so other apps can record it
/// from the "Cam2Mac Microphone" input.
///
/// The driver publishes a hidden output device, "Cam2Mac Microphone Feed", and loops whatever is played into it to
/// the visible input device. Audio arrives from WebRTC in 10 ms buffers and is played from a short FIFO: playback
/// starts once `prebufferFrames` are queued (absorbs network jitter), and the oldest frames are dropped past
/// `maximumFrames` (the phone's clock drifting ahead of the Mac's). Does nothing when the driver isn't installed.
nonisolated
final class MicrophoneFeed: @unchecked Sendable {
    static let feedDeviceUID = "Cam2MacMicrophoneFeed_UID"
    static let microphoneDeviceUID = "Cam2MacMicrophone_UID"
    private static let sampleRate = 48_000.0
    private static let prebufferFrames = 1_440 // 30 ms
    private static let maximumFrames = 7_200 // 150 ms

    private struct FIFO {
        var samples = [Float]()
        var isPlaying = false
    }

    private let fifo = OSAllocatedUnfairLock(initialState: FIFO())
    private let queue = DispatchQueue(label: "microphone.feed")
    // Confined to `queue`.
    private var engine: AVAudioEngine?

    /// Whether the driver is installed (its devices exist).
    static var isDriverInstalled: Bool {
        device(withUID: microphoneDeviceUID) != nil
    }

    /// Queues decoded phone audio (any format WebRTC hands out; 48 kHz mono Int16 in practice).
    func enqueue(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.sampleRate == Self.sampleRate else { return }
        let frames = Int(buffer.frameLength)
        var samples = [Float](repeating: 0, count: frames)
        if let channel = buffer.int16ChannelData?[0] {
            for index in 0..<frames { samples[index] = Float(channel[index]) / Float(Int16.max) }
        } else if let channel = buffer.floatChannelData?[0] {
            for index in 0..<frames { samples[index] = channel[index] }
        } else {
            return
        }
        let converted = samples
        fifo.withLock { state in
            state.samples.append(contentsOf: converted)
            if state.samples.count > Self.maximumFrames {
                state.samples.removeFirst(state.samples.count - Self.maximumFrames)
            }
        }
        queue.async { [self] in startIfNeeded() }
    }

    /// Stops playback and drops queued audio (the sender went away).
    func stop() {
        fifo.withLock { $0 = FIFO() }
        queue.async { [self] in
            engine?.stop()
            engine = nil
        }
    }

    // MARK: - Queue-confined

    /// Also restarts an engine that stopped by itself: AVAudioEngine stops when its device's configuration changes
    /// (another app opening the microphone, Core Audio rebuilding its device list).
    private func startIfNeeded() {
        if let engine {
            guard !engine.isRunning else { return }
            engine.stop()
            self.engine = nil
            debugPrint("⚠️ The Cam2Mac Microphone feed stopped; restarting it")
        }
        guard let device = Self.device(withUID: Self.feedDeviceUID) else { return }
        let engine = AVAudioEngine()
        guard let outputUnit = engine.outputNode.audioUnit else { return }
        var deviceID = device
        let status = AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            debugPrint("❌ Couldn't select the Cam2Mac Microphone feed device:", status)
            return
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1)!
        let source = AVAudioSourceNode(format: format) { [fifo] _, _, frameCount, bufferList -> OSStatus in
            let output = UnsafeMutableAudioBufferListPointer(bufferList)[0].mData!.assumingMemoryBound(to: Float.self)
            let wanted = Int(frameCount)
            // The output pointer is only used inside the lock, on this render thread.
            fifo.withLockUnchecked { state in
                if !state.isPlaying, state.samples.count >= Self.prebufferFrames {
                    state.isPlaying = true
                }
                let available = state.isPlaying ? min(wanted, state.samples.count) : 0
                state.samples.withUnsafeBufferPointer { samples in
                    output.update(from: samples.baseAddress!, count: available)
                }
                state.samples.removeFirst(available)
                if available < wanted {
                    // Ran dry: silence, then wait for a new prebuffer.
                    output.advanced(by: available).update(repeating: 0, count: wanted - available)
                    state.isPlaying = false
                }
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            self.engine = engine
            debugPrint("🎙️ Feeding the Cam2Mac Microphone")
        } catch {
            debugPrint("❌ Couldn't start the Cam2Mac Microphone feed:", error)
        }
    }

    private static func device(withUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }
}
