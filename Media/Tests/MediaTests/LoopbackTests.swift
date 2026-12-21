import AVFAudio
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import Testing
import Transport
@testable import Media

/// A sender and a receiver in one process, signaling through `ControlMessage` round trips
/// (encoded and decoded, as on the wire), with synthetic 720p camera frames and a 440 Hz tone
/// in place of the microphone.
@Suite("Media loopback", .serialized)
struct LoopbackTests {
    @Test(.timeLimit(.minutes(1)))
    func videoReachesReceiverAtFullResolution() async throws {
        let loop = Loopback()
        loop.sender.start()

        let frames = await loop.pushFrames(until: { loop.received.count >= 30 }, timeout: .seconds(15))

        #expect(loop.senderStates.contains(.connected))
        #expect(loop.receiverStates.contains(.connected))
        #expect(frames.count >= 30)
        let last = try #require(frames.last)
        #expect(last.width == 1280 && last.height == 720, "Resolution must not ramp up from a small size")
        #expect(last.format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        #expect(last.ioSurface)
        loop.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func restartingTheSenderStartsANewSession() async throws {
        let loop = Loopback()
        loop.sender.start()
        _ = await loop.pushFrames(until: { loop.received.count >= 5 }, timeout: .seconds(15))

        loop.received.reset()
        loop.sender.start()
        let frames = await loop.pushFrames(until: { loop.received.count >= 5 }, timeout: .seconds(15))

        #expect(frames.count >= 5)
        loop.stop()
    }

    /// Noise doesn't compress, so the encoder runs at whatever the cap allows.
    @Test(.timeLimit(.minutes(1)))
    func videoBitrateStaysWithinTheCap() async throws {
        let loop = Loopback()
        loop.sender.start()
        _ = await loop.pushFrames(until: { loop.received.count >= 10 }, timeout: .seconds(15), noise: true)

        let start = try #require(await loop.sender.videoSenderStatistics())
        let startTime = ContinuousClock.now
        _ = await loop.pushFrames(until: { false }, timeout: .seconds(6), noise: true)
        let end = try #require(await loop.sender.videoSenderStatistics())
        let seconds = Double((ContinuousClock.now - startTime).components.seconds)
        let bitrate = Double(end.bytesSent - start.bytesSent) * 8 / seconds

        #expect(end.maximumBitrate == MediaConfiguration.maximumVideoBitrate)
        #expect(bitrate <= Double(MediaConfiguration.maximumVideoBitrate) * 1.15, "Sent \(Int(bitrate)) bps")
        loop.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func microphoneAudioReachesReceiver() async throws {
        let loop = Loopback()
        loop.sender.start()

        _ = await loop.pushFrames(until: { loop.audio.count >= 100 }, timeout: .seconds(15))

        let buffers = loop.audio.snapshot()
        #expect(buffers.count >= 100, "Got \(buffers.count) audio buffers")
        // Opus is lossy; the tone is sent at 0.3.
        let peak = buffers.suffix(50).map(\.peak).max() ?? 0
        #expect(peak > 0.2 && peak < 0.4, "Peak \(peak)")
        #expect(buffers.last?.sampleRate == 48_000)
        loop.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func mutedMicrophoneSendsSilence() async throws {
        let loop = Loopback()
        loop.sender.start()
        _ = await loop.pushFrames(until: { loop.audio.count >= 50 }, timeout: .seconds(15))

        loop.sender.isMicrophoneMuted = true
        try await Task.sleep(for: .milliseconds(300))
        loop.audio.reset()
        _ = await loop.pushFrames(until: { loop.audio.count >= 50 }, timeout: .seconds(15))

        #expect(loop.sender.isMicrophoneMuted)
        #expect((loop.audio.snapshot().map(\.peak).max() ?? 1) < 0.01)
        loop.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func videoOnlyOfferStillStreams() async throws {
        let loop = Loopback()
        loop.sender.start(sendsAudio: false)

        let frames = await loop.pushFrames(until: { loop.received.count >= 10 }, timeout: .seconds(15))

        #expect(frames.count >= 10)
        #expect(loop.audio.count == 0)
        loop.stop()
    }

    @Test
    func peakLevelReadsInt16AndFloatBuffers() throws {
        let int16 = try #require(AVAudioPCMBuffer(pcmFormat: AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false)!, frameCapacity: 4))
        int16.frameLength = 4
        int16.int16ChannelData![0].update(from: [0, 1000, -16384, 200], count: 4)
        #expect(abs(int16.peakLevel - 0.5) < 0.001)

        let float = try #require(AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!, frameCapacity: 2))
        float.frameLength = 2
        float.floatChannelData![1].update(from: [0.1, -0.7], count: 2)
        #expect(abs(float.peakLevel - 0.7) < 0.001)
    }

    @Test
    func sampleBufferWrapsPixelBuffer() throws {
        let pixelBuffer = try #require(makeFrame(index: 0))
        let sampleBuffer = try #require(SendableSampleBuffer(pixelBuffer: pixelBuffer))
        #expect(CMSampleBufferGetImageBuffer(sampleBuffer.value) === pixelBuffer)
    }
}

private struct ReceivedFrame: Sendable {
    let width: Int
    let height: Int
    let format: OSType
    let ioSurface: Bool
}

private struct ReceivedAudio: Sendable {
    let peak: Float
    let sampleRate: Double
}

private final class Loopback: Sendable {
    let received = Collector<ReceivedFrame>()
    let audio = Collector<ReceivedAudio>()
    private let senderStateLog = Collector<MediaSessionState>()
    private let receiverStateLog = Collector<MediaSessionState>()
    let sender: MediaSender
    let receiver: MediaReceiver

    var senderStates: [MediaSessionState] { senderStateLog.snapshot() }
    var receiverStates: [MediaSessionState] { receiverStateLog.snapshot() }

    init() {
        let toSender = Forwarder<MediaSender>()
        let toReceiver = Forwarder<MediaReceiver>()
        receiver = MediaReceiver(
            onSignal: { message in toSender.target?.handle(Self.wire(message)) },
            onStateChanged: { [receiverStateLog] in receiverStateLog.append($0) },
            onFrame: { [received] buffer in
                received.append(ReceivedFrame(
                    width: CVPixelBufferGetWidth(buffer),
                    height: CVPixelBufferGetHeight(buffer),
                    format: CVPixelBufferGetPixelFormatType(buffer),
                    ioSurface: CVPixelBufferGetIOSurface(buffer) != nil
                ))
            },
            onAudio: { [audio] buffer in
                audio.append(ReceivedAudio(peak: buffer.peakLevel, sampleRate: buffer.format.sampleRate))
            }
        )
        sender = MediaSender(
            testTone: 440,
            onSignal: { message in toReceiver.target?.handle(Self.wire(message)) },
            onStateChanged: { [senderStateLog] in senderStateLog.append($0) }
        )
        toSender.target = sender
        toReceiver.target = receiver
    }

    func stop() {
        sender.stop()
        receiver.stop()
    }

    /// Pushes 30 fps frames until `condition` holds or `timeout` passes; returns what arrived.
    func pushFrames(until condition: () -> Bool, timeout: Duration, noise: Bool = false) async -> [ReceivedFrame] {
        let deadline = ContinuousClock.now + timeout
        var index = 0
        while !condition(), ContinuousClock.now < deadline {
            if let frame = makeFrame(index: index, noise: noise) {
                sender.push(frame, timestampNs: Int64(DispatchTime.now().uptimeNanoseconds))
            }
            index += 1
            try? await Task.sleep(for: .milliseconds(33))
        }
        return received.snapshot()
    }

    private static func wire(_ message: ControlMessage) -> ControlMessage {
        try! ControlMessage.decode(message.encoded())
    }
}

private final class Collector<Element: Sendable>: Sendable {
    private let elements = Mutex([Element]())
    var count: Int { elements.withLock { $0.count } }
    func append(_ element: Element) { elements.withLock { $0.append(element) } }
    func snapshot() -> [Element] { elements.withLock { $0 } }
    func reset() { elements.withLock { $0.removeAll() } }
}

/// A weak link between the loopback's two ends, which signal each other.
private final class Forwarder<Target: AnyObject & Sendable>: Sendable {
    private struct Weak { weak var target: Target? }
    private let link = Mutex(Weak())
    var target: Target? {
        get { link.withLock { $0.target } }
        set { link.withLock { $0.target = newValue } }
    }
}

private func makeFrame(index: Int, noise: Bool = false) -> CVPixelBuffer? {
    var pixelBuffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixelBuffer)
    guard let pixelBuffer else { return nil }
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) else { continue }
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
        for row in 0..<CVPixelBufferGetHeightOfPlane(pixelBuffer, plane) {
            let rowStart = base + row * bytesPerRow
            if noise {
                arc4random_buf(rowStart, bytesPerRow)
            } else {
                memset(rowStart, plane == 0 ? Int32((row + index * 4) & 0xFF) : 128, bytesPerRow)
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    return pixelBuffer
}
