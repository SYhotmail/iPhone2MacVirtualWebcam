// Checks an installed Cam2Mac Microphone driver: plays a 440 Hz tone into the hidden feed device and records the
// "Cam2Mac Microphone" input for 2 seconds. Run with: swift AudioDriver/loopback-test.swift
// (Recording asks for microphone access for the terminal the first time.)
// With --record it only records the microphone for 3 seconds and prints its level: what other apps hear while a
// phone streams through the Cam2Mac app.
import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation

func device(_ uid: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cfUID = uid as CFString
    var id = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = withUnsafeMutablePointer(to: &cfUID) {
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                   UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
    }
    return status == noErr && id != kAudioObjectUnknown ? id : nil
}

func select(_ device: AudioDeviceID, on unit: AudioUnit) {
    var id = device
    let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &id, UInt32(MemoryLayout<AudioDeviceID>.size))
    precondition(status == noErr, "Couldn't select device \(device): \(status)")
}

guard let feed = device("Cam2MacMicrophoneFeed_UID"), let microphone = device("Cam2MacMicrophone_UID") else {
    print("FAIL: driver not installed (devices not found)")
    exit(1)
}
print("Found feed device \(feed) and microphone device \(microphone)")

let recordOnly = CommandLine.arguments.contains("--record")
let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
let player = AVAudioEngine()
select(feed, on: player.outputNode.audioUnit!)
var phase = 0.0
let tone = AVAudioSourceNode(format: format) { _, _, frames, list -> OSStatus in
    let out = UnsafeMutableAudioBufferListPointer(list)[0].mData!.assumingMemoryBound(to: Float.self)
    for frame in 0..<Int(frames) {
        out[frame] = Float(sin(phase) * 0.3)
        phase += 2 * .pi * 440 / 48_000
    }
    return noErr
}
player.attach(tone)
player.connect(tone, to: player.mainMixerNode, format: format)

// Records with a raw IOProc: AVAudioEngine's input tap sometimes delivers nothing from a non-default device.
let lock = NSLock()
var samples = [Float]()
let inputSampleRate = 48_000.0
var procID: AudioDeviceIOProcID?
let created = AudioDeviceCreateIOProcIDWithBlock(&procID, microphone, nil) { _, input, _, _, _ in
    let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard let buffer = list.first, let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
    lock.withLock { samples.append(contentsOf: UnsafeBufferPointer(start: data, count: count)) }
}
precondition(created == noErr, "Couldn't record the microphone: \(created)")

if !recordOnly { try player.start() }
AudioDeviceStart(microphone, procID)
Thread.sleep(forTimeInterval: recordOnly ? 3 : 2)
AudioDeviceStop(microphone, procID)
AudioDeviceDestroyIOProcID(microphone, procID!)
player.stop()

let recorded = lock.withLock { samples }
if recordOnly {
    let peak = recorded.map(abs).max() ?? 0
    let rms = (recorded.reduce(0) { $0 + $1 * $1 } / Float(max(recorded.count, 1))).squareRoot()
    print("Recorded \(recorded.count) frames from Cam2Mac Microphone: peak \(peak), RMS \(rms)")
    exit(0)
}
let tail = recorded.suffix(48_000)
let peak = tail.map(abs).max() ?? 0
var crossings = 0
for (previous, current) in zip(tail, tail.dropFirst()) where (previous >= 0) != (current >= 0) { crossings += 1 }
let hz = Double(crossings) / 2 / (Double(tail.count) / inputSampleRate)
print("Recorded \(recorded.count) frames at \(inputSampleRate) Hz: peak \(peak), about \(Int(hz)) Hz")
if peak > 0.2, abs(hz - 440) < 20 {
    print("PASS")
} else {
    print("FAIL: expected a 440 Hz tone at about 0.3")
    exit(1)
}
