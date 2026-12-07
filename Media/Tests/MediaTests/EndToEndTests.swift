import CoreVideo
import Foundation
import Network
import Testing
@testable import Transport
@testable import Media

/// The apps' wiring over a real local connection: pairing hello, then WebRTC signaling on the
/// control stream, then video over WebRTC. TCP stands in for QUIC (the QUIC listener needs a
/// Keychain identity); the control-stream code is the same for both.
@Suite("Media end to end", .serialized)
struct EndToEndTests {
    @Test(.timeLimit(.minutes(1)))
    func signalingOverControlStreamDeliversVideoAndKeepsSessionAlive() async throws {
        let port = UInt16.random(in: 41_000...48_999)
        let frames = Counter()
        let unavailable = Counter()

        let server = FrameStreamServer(transport: .tcp)
        let receiver = MediaReceiver(
            onSignal: { message in Task { await server.send(message) } },
            onStateChanged: { _ in },
            onFrame: { _ in frames.increment() }
        )
        await server.setHelloAuthorizer { _ in .accepted }
        await server.setControlMessageHandler { receiver.handle($0) }
        await server.setStreamUnavailableHandler {
            unavailable.increment()
            receiver.stop()
        }
        try await server.start(on: port)

        let client = FrameStreamClient(connectionFactory: { destination in
            NWConnectionAdapter(connection: NWConnection(to: destination.endpoint, using: .tcp))
        })
        let sender = MediaSender(
            testTone: 440,
            onSignal: { message in Task { await client.send(message) } },
            onStateChanged: { _ in }
        )
        await client.setControlMessageHandler { sender.handle($0) }
        await client.setStatusChangedHandler { status in
            if status == .connected { sender.start() }
        }
        let hello = PairingHello.hello(clientID: UUID(), secret: Data(repeating: 1, count: 32))
        await client.connect(to: try #require(.host("127.0.0.1", port: port, pinnedFingerprint: Data(), hello: hello)))

        // Video arrives...
        try await pushFrames(to: sender, for: .seconds(10)) { frames.value >= 30 }
        #expect(frames.value >= 30)

        // ...and keeps arriving past the server's silence timeout: pings keep the control stream alive.
        let before = frames.value
        try await pushFrames(to: sender, for: .seconds(FrameStreamServer.authenticatedInactivityTimeout + 1.5)) { false }
        #expect(frames.value > before + 60)
        #expect(unavailable.value == 0, "The server must not close a pinging sender")

        sender.stop()
        await client.disconnect()
        await server.stop()
    }
}

private func pushFrames(to sender: MediaSender, for duration: Duration, until done: () -> Bool) async throws {
    let deadline = ContinuousClock.now + duration
    var pool: CVPixelBufferPool?
    CVPixelBufferPoolCreate(nil, nil, [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelBufferWidthKey: 1280,
        kCVPixelBufferHeightKey: 720,
        kCVPixelBufferIOSurfacePropertiesKey: [:],
    ] as CFDictionary, &pool)
    let framePool = try #require(pool)
    while !done(), ContinuousClock.now < deadline {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, framePool, &pixelBuffer)
        if let pixelBuffer {
            sender.push(pixelBuffer, timestampNs: Int64(DispatchTime.now().uptimeNanoseconds))
        }
        try await Task.sleep(for: .milliseconds(33))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
