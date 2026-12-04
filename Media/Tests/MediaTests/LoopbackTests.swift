import CoreMedia
import CoreVideo
import Foundation
import Testing
import Transport
@testable import Media

/// A sender and a receiver in one process, signaling through `ControlMessage` round trips
/// (encoded and decoded, as on the wire), with synthetic 720p camera frames.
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

private final class Loopback: @unchecked Sendable {
    let received = Collector<ReceivedFrame>()
    private let senderStateLog = Collector<MediaSessionState>()
    private let receiverStateLog = Collector<MediaSessionState>()
    private(set) var sender: MediaSender!
    private(set) var receiver: MediaReceiver!

    var senderStates: [MediaSessionState] { senderStateLog.snapshot() }
    var receiverStates: [MediaSessionState] { receiverStateLog.snapshot() }

    init() {
        receiver = MediaReceiver(
            onSignal: { [weak self] message in self?.sender.handle(Self.wire(message)) },
            onStateChanged: { [receiverStateLog] in receiverStateLog.append($0) },
            onFrame: { [received] buffer in
                received.append(ReceivedFrame(
                    width: CVPixelBufferGetWidth(buffer),
                    height: CVPixelBufferGetHeight(buffer),
                    format: CVPixelBufferGetPixelFormatType(buffer),
                    ioSurface: CVPixelBufferGetIOSurface(buffer) != nil
                ))
            }
        )
        sender = MediaSender(
            onSignal: { [weak self] message in self?.receiver.handle(Self.wire(message)) },
            onStateChanged: { [senderStateLog] in senderStateLog.append($0) }
        )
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

private final class Collector<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements = [Element]()
    var count: Int { lock.withLock { elements.count } }
    func append(_ element: Element) { lock.withLock { elements.append(element) } }
    func snapshot() -> [Element] { lock.withLock { elements } }
    func reset() { lock.withLock { elements.removeAll() } }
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
