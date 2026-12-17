import Foundation
import Synchronization
import Testing
@testable import Recording

@Suite("FFmpeg forwarder", .serialized, .enabled(if: !FFmpegTestSupport.executables.isEmpty))
struct FFmpegForwarderTests {
    @Test(.timeLimit(.minutes(1)), arguments: FFmpegTestSupport.executables)
    func forwardsMPEGTSOverUDP(_ executable: URL) async throws {
        let datagrams = try await forward(executable, scheme: "udp")
        #expect(datagrams.count > 10)
        let odd = datagrams.filter { $0.first != 0x47 }
        #expect(odd.isEmpty, "\(odd.count)/\(datagrams.count): \(odd.prefix(3).map { "\($0.count)B \($0.prefix(8).map { String(format: "%02x", $0) }.joined())" })")
    }

    @Test(.timeLimit(.minutes(1)), arguments: FFmpegTestSupport.executables)
    func forwardsRTP(_ executable: URL) async throws {
        let datagrams = try await forward(executable, scheme: "rtp")
        #expect(datagrams.count > 10)
        #expect(datagrams.allSatisfy { $0.count > 12 && $0[0] == 0x80 && $0[1] & 0x7F == 33 })
    }

    @Test(.timeLimit(.minutes(1)), arguments: FFmpegTestSupport.executables)
    func deadFFmpegDoesNotCrashAndReportsError(_ executable: URL) async throws {
        let target = try #require(StreamTarget("rtmp://127.0.0.1:1/live/SECRET"))
        let exits = ExitBox()
        let forwarder = try FFmpegForwarder(executableURL: executable, target: target) { exits.set($0) }
        try await TestMedia.encode(seconds: 3, withAudio: true, into: SegmentEncoder(consumers: [forwarder]))

        let exit = try #require(exits.value)
        #expect(exit.status != 0)
        #expect(!exit.wasRequested)
        #expect(!exit.lastErrorLines.isEmpty)
        #expect(!exit.lastErrorLines.joined().contains("SECRET"))
    }

    /// A destination that stops accepting data (FFmpeg alive but not reading) must not hang `finish`.
    @Test(.timeLimit(.minutes(1)))
    func stalledFFmpegIsStoppedAndFinishReturns() async throws {
        let stalled = try FFmpegTestSupport.script("exec sleep 600", name: "stalled-ffmpeg")
        let target = try #require(StreamTarget("rtmp://example.com/live/secret"))
        let exits = ExitBox()
        let forwarder = try FFmpegForwarder(executableURL: stalled, target: target, stallTimeout: .seconds(1)) {
            exits.set($0)
        }
        let chunk = MediaSegment(kind: .media, data: Data(repeating: 0, count: 256 * 1024), duration: 1)
        for _ in 0..<4 {
            await forwarder.receive(chunk)
        }
        await forwarder.finish()
        let exit = try #require(exits.value)
        #expect(!exit.wasRequested)
        #expect(exit.lastErrorLines.last == FFmpegForwarder.stallMessage)
    }

    private func forward(_ executable: URL, scheme: String) async throws -> [Data] {
        let collector = try UDPCollector()
        defer { collector.close() }
        let host = FFmpegTestSupport.hostAddress(for: executable)
        let target = try #require(StreamTarget("\(scheme)://\(host):\(collector.port)"))
        let exits = ExitBox()
        let forwarder = try FFmpegForwarder(executableURL: executable, target: target) { exits.set($0) }
        try await TestMedia.encode(seconds: 3, withAudio: true, into: SegmentEncoder(consumers: [forwarder]))
        try await Task.sleep(for: .milliseconds(500))
        #expect(exits.value?.status == 0)
        #expect(exits.value?.wasRequested == true)
        return collector.datagrams
    }
}

private final class ExitBox: Sendable {
    private let exit = Mutex<FFmpegExit?>(nil)
    func set(_ value: FFmpegExit) { exit.withLock { $0 = value } }
    var value: FFmpegExit? { exit.withLock { $0 } }
}
