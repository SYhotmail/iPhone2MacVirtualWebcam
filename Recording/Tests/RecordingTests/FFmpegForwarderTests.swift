import Foundation
import Testing
@testable import Recording

@Suite("FFmpeg forwarder", .serialized, .enabled(if: !FFmpegTestSupport.runners.isEmpty))
struct FFmpegForwarderTests {
    @Test(.timeLimit(.minutes(1)), arguments: FFmpegTestSupport.runners)
    func forwardsMPEGTSOverUDP(_ runner: FFmpegRunner) async throws {
        let datagrams = try await forward(runner, scheme: "udp")
        #expect(datagrams.count > 10)
        let odd = datagrams.filter { $0.first != 0x47 }
        #expect(odd.isEmpty, "\(odd.count)/\(datagrams.count): \(odd.prefix(3).map { "\($0.count)B \($0.prefix(8).map { String(format: "%02x", $0) }.joined())" })")
    }

    @Test(.timeLimit(.minutes(1)), arguments: FFmpegTestSupport.runners)
    func forwardsRTP(_ runner: FFmpegRunner) async throws {
        let datagrams = try await forward(runner, scheme: "rtp")
        #expect(datagrams.count > 10)
        #expect(datagrams.allSatisfy { $0.count > 12 && $0[0] == 0x80 && $0[1] & 0x7F == 33 })
    }

    @Test(.timeLimit(.minutes(1)), arguments: FFmpegTestSupport.runners)
    func deadFFmpegDoesNotCrashAndReportsError(_ runner: FFmpegRunner) async throws {
        let target = try #require(StreamTarget("rtmp://127.0.0.1:1/live/SECRET"))
        let exits = ExitBox()
        let forwarder = try await FFmpegForwarder(runner: runner, target: target) { exits.set($0) }
        try await TestMedia.encode(seconds: 3, withAudio: true, into: SegmentEncoder(consumers: [forwarder]))

        let exit = try #require(exits.value)
        #expect(exit.status != 0)
        #expect(!exit.wasRequested)
        #expect(!exit.lastErrorLines.isEmpty)
        #expect(!exit.lastErrorLines.joined().contains("SECRET"))
    }

    private func forward(_ runner: FFmpegRunner, scheme: String) async throws -> [Data] {
        let collector = try UDPCollector()
        defer { collector.close() }
        let host = FFmpegTestSupport.hostAddress(for: runner)
        let target = try #require(StreamTarget("\(scheme)://\(host):\(collector.port)"))
        let exits = ExitBox()
        let forwarder = try await FFmpegForwarder(runner: runner, target: target) { exits.set($0) }
        try await TestMedia.encode(seconds: 3, withAudio: true, into: SegmentEncoder(consumers: [forwarder]))
        try await Task.sleep(for: .milliseconds(500))
        #expect(exits.value?.status == 0)
        #expect(exits.value?.wasRequested == true)
        return collector.datagrams
    }
}

private final class ExitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var exit: FFmpegExit?
    func set(_ value: FFmpegExit) { lock.lock(); exit = value; lock.unlock() }
    var value: FFmpegExit? { lock.lock(); defer { lock.unlock() }; return exit }
}
