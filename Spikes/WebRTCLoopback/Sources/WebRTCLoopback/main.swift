// Phase 0 spike (throwaway). Answers, on macOS, without a camera or microphone:
//  1. Does the receiver get decoded video as a CVPixelBuffer (for processSampleBuffer)?
//  2. Can the receiver get decoded remote PCM with nothing played on the speakers?
//  3. Which video codecs (H.264 / H.265) negotiate and decode?
//  4. Which interfaces ICE gathers host candidates on with no STUN/TURN (awdl0?).
//
// Usage: swift run WebRTCLoopback [H264|H265] [seconds]

import AVFoundation
import CoreVideo
import Darwin
import Foundation
import LiveKitWebRTC

let codecName = CommandLine.arguments.count > 1 ? CommandLine.arguments[1].uppercased() : "H264"
let runSeconds = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2]) ?? 10 : 10
let width = 1280, height = 720, fps = 30

func log(_ s: String) { print("[\(String(format: "%6.2f", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 1000)))] \(s)") }

// MARK: - Sender audio: a 440 Hz tone pushed into the ADM input instead of a microphone

final class ToneInput: NSObject, LKRTCAudioDeviceModuleDelegate {
    private var phase = 0.0
    private var sourceNode: AVAudioSourceNode?

    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, engine: AVAudioEngine, configureInputFromSource source: AVAudioNode?,
                           toDestination destination: AVAudioNode, format: AVAudioFormat, context: [AnyHashable: Any]) -> Int {
        log("sender ADM configureInput source=\(source.map { "\(type(of: $0))" } ?? "nil") format=\(format)")
        let rate = format.sampleRate
        let node = AVAudioSourceNode(format: format) { [unowned self] _, _, frameCount, abl -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(abl)
            for frame in 0..<Int(frameCount) {
                let sample = Float(sin(phase) * 0.3)
                phase += 2 * .pi * 440 / rate
                for b in buffers {
                    if format.commonFormat == .pcmFormatInt16 {
                        b.mData!.assumingMemoryBound(to: Int16.self)[frame] = Int16(sample * 32767)
                    } else {
                        b.mData!.assumingMemoryBound(to: Float.self)[frame] = sample
                    }
                }
            }
            return noErr
        }
        if let old = sourceNode { engine.detach(old) }
        engine.attach(node)
        engine.connect(node, to: destination, format: format)
        sourceNode = node
        return 0
    }

    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, engine: AVAudioEngine, configureOutputFromSource source: AVAudioNode,
                           toDestination destination: AVAudioNode?, format: AVAudioFormat, context: [AnyHashable: Any]) -> Int { 0 }
    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, didReceiveSpeechActivityEvent e: LKRTCSpeechActivityEvent) {}
    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, didCreateEngine engine: AVAudioEngine) -> Int { 0 }
    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, willEnableEngine engine: AVAudioEngine, isPlayoutEnabled p: Bool,
                           isRecordingEnabled r: Bool, isVoiceProcessingEnabled v: Bool) -> Int {
        log("ADM willEnableEngine playout=\(p) recording=\(r) vp=\(v)"); return 0
    }
    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, willStartEngine engine: AVAudioEngine, isPlayoutEnabled p: Bool, isRecordingEnabled r: Bool) -> Int {
        log("ADM willStartEngine playout=\(p) recording=\(r) manual=\(engine.isInManualRenderingMode)"); return 0
    }
    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, didStopEngine engine: AVAudioEngine, isPlayoutEnabled p: Bool, isRecordingEnabled r: Bool) -> Int { 0 }
    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, didDisableEngine engine: AVAudioEngine, isPlayoutEnabled p: Bool, isRecordingEnabled r: Bool) -> Int { 0 }
    func audioDeviceModule(_ m: LKRTCAudioDeviceModule, willReleaseEngine engine: AVAudioEngine) -> Int { 0 }
    func audioDeviceModuleDidUpdateDevices(_ m: LKRTCAudioDeviceModule) {}
}

// MARK: - Receiver sinks

final class VideoSink: NSObject, LKRTCVideoRenderer {
    private let lock = NSLock()
    private(set) var frames = 0
    private(set) var lastDescription = "none"

    func setSize(_ size: CGSize) { log("receiver video size \(size)") }
    func renderFrame(_ frame: LKRTCVideoFrame?) {
        guard let frame else { return }
        let desc: String
        if let cv = frame.buffer as? LKRTCCVPixelBuffer {
            let pb = cv.pixelBuffer
            let fmt = CVPixelBufferGetPixelFormatType(pb)
            let fourcc = String(bytes: [24, 16, 8, 0].map { UInt8((fmt >> $0) & 0xFF) }, encoding: .ascii) ?? "\(fmt)"
            desc = "CVPixelBuffer \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) \(fourcc) iosurface=\(CVPixelBufferGetIOSurface(pb) != nil) rotation=\(frame.rotation.rawValue)"
        } else {
            desc = "non-CV buffer \(type(of: frame.buffer)) \(frame.width)x\(frame.height)"
        }
        lock.lock(); frames += 1; lastDescription = desc; lock.unlock()
    }
}

final class AudioSink: NSObject, LKRTCAudioRenderer {
    private let lock = NSLock()
    private(set) var buffers = 0
    private(set) var samples = 0
    private(set) var zeroCrossings = 0
    private(set) var peak: Float = 0
    private(set) var format = "none"
    private var last: Float = 0

    func render(pcmBuffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        buffers += 1
        format = "\(pcmBuffer.format)"
        let n = Int(pcmBuffer.frameLength)
        samples += n
        if let ch = pcmBuffer.floatChannelData?[0] {
            for i in 0..<n { let s = ch[i]; peak = max(peak, abs(s)); if (s >= 0) != (last >= 0) { zeroCrossings += 1 }; last = s }
        } else if let ch = pcmBuffer.int16ChannelData?[0] {
            for i in 0..<n { let s = Float(ch[i]) / 32768; peak = max(peak, abs(s)); if (s >= 0) != (last >= 0) { zeroCrossings += 1 }; last = s }
        }
    }

    var estimatedHz: Double { samples == 0 ? 0 : Double(zeroCrossings) / 2 / (Double(samples) / 48_000) }
}

// MARK: - Peer

final class Peer: NSObject, LKRTCPeerConnectionDelegate {
    let name: String
    var pc: LKRTCPeerConnection!
    var onCandidate: ((LKRTCIceCandidate) -> Void)?
    var onTrack: ((LKRTCRtpTransceiver) -> Void)?
    private(set) var candidates: [String] = []
    private(set) var iceState: LKRTCIceConnectionState = .new

    init(name: String) { self.name = name }

    func peerConnection(_ pc: LKRTCPeerConnection, didChange s: LKRTCSignalingState) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: LKRTCPeerConnection) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didChange s: LKRTCIceConnectionState) {
        iceState = s; log("\(name) ICE \(s.rawValue) (\(["new", "checking", "connected", "completed", "failed", "disconnected", "closed"][min(s.rawValue, 6)]))")
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didChange s: LKRTCIceGatheringState) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didGenerate c: LKRTCIceCandidate) { candidates.append(c.sdp); onCandidate?(c) }
    func peerConnection(_ pc: LKRTCPeerConnection, didRemove c: [LKRTCIceCandidate]) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didOpen dc: LKRTCDataChannel) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didStartReceivingOn t: LKRTCRtpTransceiver) { onTrack?(t) }
}

// MARK: - Helpers

func interfaceByAddress() -> [String: String] {
    var map: [String: String] = [:]
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0 else { return map }
    defer { freeifaddrs(ifap) }
    var p = ifap
    while let ifa = p?.pointee {
        defer { p = ifa.ifa_next }
        guard let sa = ifa.ifa_addr, [UInt8(AF_INET), UInt8(AF_INET6)].contains(sa.pointee.sa_family) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            map[String(cString: host).components(separatedBy: "%").first!] = String(cString: ifa.ifa_name)
        }
    }
    return map
}

func waitFor<T>(_ body: (@escaping (T) -> Void) -> Void) -> T {
    var result: T?
    let sem = DispatchSemaphore(value: 0)
    body { result = $0; sem.signal() }
    sem.wait()
    return result!
}

func makeFrame(pool: CVPixelBufferPool, index: Int) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
    let buffer = pb!
    CVPixelBufferLockBaseAddress(buffer, [])
    for plane in 0..<2 {
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
        for y in 0..<rows { memset(base + y * stride, plane == 0 ? Int32((y + index * 4) & 0xFF) : 128, stride) }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
}

// MARK: - H.265: the default factories don't list it, so wrap them and add LiveKit's H.265 classes

final class EncoderFactory: NSObject, LKRTCVideoEncoderFactory {
    let base = LKRTCDefaultVideoEncoderFactory()
    func createEncoder(_ info: LKRTCVideoCodecInfo) -> (any LKRTCVideoEncoder)? {
        info.name == "H265" ? LKRTCVideoEncoderH265(codecInfo: info) : base.createEncoder(info)
    }
    func supportedCodecs() -> [LKRTCVideoCodecInfo] { [LKRTCVideoCodecInfo(name: "H265")] + base.supportedCodecs() }
}

final class DecoderFactory: NSObject, LKRTCVideoDecoderFactory {
    let base = LKRTCDefaultVideoDecoderFactory()
    func createDecoder(_ info: LKRTCVideoCodecInfo) -> (any LKRTCVideoDecoder)? {
        info.name == "H265" ? LKRTCVideoDecoderH265() : base.createDecoder(info)
    }
    func supportedCodecs() -> [LKRTCVideoCodecInfo] { [LKRTCVideoCodecInfo(name: "H265")] + base.supportedCodecs() }
}

// MARK: - Run

LKRTCInitializeSSL()
if let trials = ProcessInfo.processInfo.environment["FIELD_TRIALS"] { LKRTCPeerConnectionFactory.configureFieldTrials(trials); log("field trials: \(trials)") }

let tone = ToneInput()
let senderFactory = LKRTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine, bypassVoiceProcessing: true,
                                               encoderFactory: EncoderFactory(),
                                               decoderFactory: DecoderFactory(), audioProcessingModule: nil)
let receiverFactory = LKRTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine, bypassVoiceProcessing: true,
                                                 encoderFactory: EncoderFactory(),
                                                 decoderFactory: DecoderFactory(), audioProcessingModule: nil)
senderFactory.audioDeviceModule.observer = tone
log("sender manual rendering -> \(senderFactory.audioDeviceModule.setManualRenderingMode(true))")
log("receiver manual rendering -> \(receiverFactory.audioDeviceModule.setManualRenderingMode(true))")

let videoCodecs = senderFactory.rtpSenderCapabilities(forKind: kLKRTCMediaStreamTrackKindVideo).codecs
log("sender video codecs: \(videoCodecs.map { $0.mimeType })")

let config = LKRTCConfiguration()
config.iceServers = []
config.sdpSemantics = .unifiedPlan
config.continualGatheringPolicy = .gatherContinually
let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

let sender = Peer(name: "sender"), receiver = Peer(name: "receiver")
sender.pc = senderFactory.peerConnection(with: config, constraints: constraints, delegate: sender)
receiver.pc = receiverFactory.peerConnection(with: config, constraints: constraints, delegate: receiver)
sender.onCandidate = { c in receiver.pc.add(c) { if let e = $0 { log("receiver addIce error \(e)") } } }
receiver.onCandidate = { c in sender.pc.add(c) { if let e = $0 { log("sender addIce error \(e)") } } }

let videoSink = VideoSink(), audioSink = AudioSink()
// The ObjC track wrapper removes its sinks when it is deallocated, so the receiver must keep it alive.
var retainedTracks: [LKRTCMediaStreamTrack] = []
let retainTracks = CommandLine.arguments.contains("--no-retain") == false
receiver.onTrack = { t in
    if let v = t.receiver.track as? LKRTCVideoTrack { v.add(videoSink); if retainTracks { retainedTracks.append(v) }; log("receiver got video track") }
    if let a = t.receiver.track as? LKRTCAudioTrack { a.add(audioSink); if retainTracks { retainedTracks.append(a) }; log("receiver got audio track") }
}

let videoSource = senderFactory.videoSource()
let capturer = LKRTCVideoCapturer(delegate: videoSource)
let videoTrack = senderFactory.videoTrack(with: videoSource, trackId: "camera")
let audioTrack = senderFactory.audioTrack(with: senderFactory.audioSource(with: nil), trackId: "mic")

let sendOnly = LKRTCRtpTransceiverInit(); sendOnly.direction = .sendOnly
let videoTransceiver = sender.pc.addTransceiver(with: videoTrack, init: sendOnly)!
_ = sender.pc.addTransceiver(with: audioTrack, init: sendOnly)!

let preferred = videoCodecs.filter { $0.mimeType.uppercased() == "VIDEO/\(codecName)" }
guard !preferred.isEmpty else { log("codec \(codecName) not offered by the encoder factory"); exit(2) }
try videoTransceiver.setCodecPreferences(preferred + videoCodecs.filter { !preferred.contains($0) }, error: ())

let offer: LKRTCSessionDescription = waitFor { done in sender.pc.offer(for: constraints) { sdp, e in if let e { fatalError("\(e)") }; done(sdp!) } }
_ = waitFor { done in sender.pc.setLocalDescription(offer) { done($0) } } as Error?
_ = waitFor { done in receiver.pc.setRemoteDescription(offer) { done($0) } } as Error?
let answer: LKRTCSessionDescription = waitFor { done in receiver.pc.answer(for: constraints) { sdp, e in if let e { fatalError("\(e)") }; done(sdp!) } }
_ = waitFor { done in receiver.pc.setLocalDescription(answer) { done($0) } } as Error?
_ = waitFor { done in sender.pc.setRemoteDescription(answer) { done($0) } } as Error?
if CommandLine.arguments.contains("--maintain-resolution") {
    let params = videoTransceiver.sender.parameters
    params.degradationPreference = NSNumber(value: LKRTCDegradationPreference.maintainResolution.rawValue)
    params.encodings.first?.minBitrateBps = 2_000_000
    params.encodings.first?.maxBitrateBps = 6_000_000
    videoTransceiver.sender.parameters = params
    log("sender: maintainResolution, 2-6 Mbps")
}
log("answer video m-line: \(answer.sdp.components(separatedBy: "\r\n").first { $0.hasPrefix("m=video") } ?? "?")")
log("answer fingerprint: \(answer.sdp.components(separatedBy: "\r\n").first { $0.hasPrefix("a=fingerprint") } ?? "?")")

var pool: CVPixelBufferPool?
CVPixelBufferPoolCreate(nil, nil, [
    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
    kCVPixelBufferIOSurfacePropertiesKey: [:],
] as CFDictionary, &pool)

var frameIndex = 0
let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "frames"))
timer.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
timer.setEventHandler {
    let pb = makeFrame(pool: pool!, index: frameIndex)
    let frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: pb), rotation: ._0,
                                timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
    videoSource.capturer(capturer, didCapture: frame)
    frameIndex += 1
}
timer.resume()

usleep(useconds_t(runSeconds * 1_000_000))
timer.cancel()

let report: LKRTCStatisticsReport = waitFor { done in receiver.pc.statistics { done($0) } }
let stats = report.statistics.values
func str(_ o: NSObject?) -> String { o.map { "\($0)" } ?? "-" }
func codecMime(_ id: NSObject?) -> String { (id as? String).flatMap { report.statistics[$0]?.values["mimeType"] as? String } ?? "?" }
for s in stats where s.type == "inbound-rtp" {
    let v = s.values
    log("inbound-rtp \(str(v["kind"])): codec=\(codecMime(v["codecId"])) decoder=\(str(v["decoderImplementation"])) framesDecoded=\(str(v["framesDecoded"])) \(str(v["frameWidth"]))x\(str(v["frameHeight"])) fps=\(str(v["framesPerSecond"])) audioSamples=\(str(v["totalSamplesReceived"])) packetsLost=\(str(v["packetsLost"]))")
}
let senderReport: LKRTCStatisticsReport = waitFor { done in sender.pc.statistics { done($0) } }
for s in senderReport.statistics.values where s.type == "outbound-rtp" {
    log("outbound-rtp \(str(s.values["kind"])): encoder=\(str(s.values["encoderImplementation"])) framesEncoded=\(str(s.values["framesEncoded"])) packetsSent=\(str(s.values["packetsSent"]))")
}
for s in stats where s.type == "candidate-pair" && (s.values["nominated"] as? NSNumber)?.boolValue == true {
    let local = report.statistics[s.values["localCandidateId"] as? String ?? ""]?.values
    log("nominated pair state=\(str(s.values["state"])) local=\(str(local?["address"])) type=\(str(local?["candidateType"])) network=\(str(local?["networkType"]))")
}

let ifaces = interfaceByAddress()
for c in sender.candidates {
    let f = c.split(separator: " ")
    let addr = f.count > 4 ? String(f[4]) : "?"
    log("sender candidate \(f.count > 7 ? String(f[7]) : "?") \(f.count > 2 ? String(f[2]) : "") \(addr) iface=\(ifaces[addr] ?? "?")")
}
log("awdl0 candidate gathered: \(sender.candidates.contains { c in let f = c.split(separator: " "); return f.count > 4 && ifaces[String(f[4])]?.hasPrefix("awdl") == true })")
log("awdl0 present on this Mac: \(ifaces.values.contains { $0.hasPrefix("awdl") })")

log("RESULT video: frames=\(videoSink.frames) last=\(videoSink.lastDescription)")
log("RESULT audio: buffers=\(audioSink.buffers) samples=\(audioSink.samples) peak=\(audioSink.peak) ~\(Int(audioSink.estimatedHz)) Hz format=\(audioSink.format)")
log("RESULT receiver ADM playing=\(receiverFactory.audioDeviceModule.playing) sender ADM recording=\(senderFactory.audioDeviceModule.recording)")
sender.pc.close(); receiver.pc.close()
exit(videoSink.frames > 0 ? 0 : 1)
