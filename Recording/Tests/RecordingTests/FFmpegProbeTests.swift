import Foundation
import Testing
@testable import Recording

@Suite("FFmpeg probe")
struct FFmpegProbeTests {
    private let version = "ffmpeg version 9.1 Copyright (c) 2000-2026 the FFmpeg developers\nbuilt with gcc\n"
    private let demuxers = """
    Formats:
     D.. = Demuxing supported
     .E. = Muxing supported
     ..d = Is a device
     ---
     D   matroska,webm   Matroska / WebM
     D   mov,mp4,m4a,3gp,3g2,mj2 QuickTime / MOV
    """
    private let muxers = """
    Formats:
     D.. = Demuxing supported
     .E. = Muxing supported
     ..d = Is a device
     ---
      E  flv             FLV (Flash Video)
      E  mpegts          MPEG-TS (MPEG-2 Transport Stream)
      E  rtp_mpegts      RTP/mpegts output format
    """
    private let protocols = """
    Supported file protocols:
    Input:
      file
      pipe
      rtmp
      srt
    Output:
      file
      pipe
      rtmp
      rtmps
      rtp
      srt
      udp
    """

    @Test func parseFindsEverything() throws {
        let capabilities = FFmpegProbe.parse(version: version, demuxers: demuxers, muxers: muxers, protocols: protocols)
        #expect(capabilities.version == "ffmpeg version 9.1")
        #expect(capabilities.demuxers.contains("mov"))
        #expect(capabilities.muxers == ["flv", "mpegts", "rtp_mpegts"])
        #expect(capabilities.protocols.isSuperset(of: ["pipe", "rtmp", "rtmps", "rtp", "srt", "udp"]))
        for url in ["rtmp://h/app/key", "rtmps://h/app/key", "rtp://h:5004", "srt://h:9000", "udp://h:1234"] {
            #expect(capabilities.missing(for: try #require(StreamTarget(url))).isEmpty)
        }
    }

    @Test func parseReportsMissingRTPMuxer() throws {
        let capabilities = FFmpegProbe.parse(version: version, demuxers: demuxers,
                                             muxers: muxers.replacingOccurrences(of: "rtp_mpegts", with: "xx"),
                                             protocols: protocols)
        #expect(capabilities.missing(for: try #require(StreamTarget("rtp://h:5004"))) == ["muxer rtp_mpegts"])
    }

    @Test func onlyOutputProtocolsCount() throws {
        let inputOnly = "Input:\n  pipe\n  rtmps\nOutput:\n  pipe\n"
        let capabilities = FFmpegProbe.parse(version: version, demuxers: demuxers, muxers: muxers, protocols: inputOnly)
        #expect(capabilities.missing(for: try #require(StreamTarget("rtmps://h/app/key"))) == ["protocol rtmps"])
    }

    @Test func dockerLaunchArguments() {
        let runner = FFmpegRunner.docker(dockerURL: URL(fileURLWithPath: "/d"), image: "img")
        let interactive = runner.launch(["-version"], interactive: true)
        #expect(interactive.executableURL.path == "/d")
        #expect(interactive.arguments == ["run", "--rm", "-i", "--name", "cam2mac-ffmpeg", "img", "-version"])
        #expect(runner.launch(["-version"], interactive: false).arguments == ["run", "--rm", "img", "-version"])
        let binary = FFmpegRunner.executable(URL(fileURLWithPath: "/f")).launch(["-version"], interactive: true)
        #expect(binary.executableURL.path == "/f" && binary.arguments == ["-version"])
    }

    @Test func probeOfMissingExecutableThrowsNotFound() async {
        await #expect(throws: FFmpegProbeError.notFound) {
            try await FFmpegProbe.probe(.executable(URL(fileURLWithPath: "/nonexistent/ffmpeg")))
        }
        await #expect(throws: FFmpegProbeError.notFound) {
            try await FFmpegProbe.probe(.docker(dockerURL: URL(fileURLWithPath: "/nonexistent/docker"), image: "x"))
        }
    }

    @Test func probeOfNonFFmpegThrowsNotRunnable() async throws {
        let script = try FFmpegTestSupport.script("echo broken >&2; exit 3")
        await #expect {
            try await FFmpegProbe.probe(.executable(script))
        } throws: { error in
            guard case FFmpegProbeError.notRunnable = error else { return false }
            return true
        }
    }

    @Test func dockerNotRunningIsReported() async throws {
        let docker = try FFmpegTestSupport.script(
            "echo 'Cannot connect to the Docker daemon at unix:///x/docker.sock. Is the docker daemon running?' >&2; exit 1")
        await #expect(throws: FFmpegProbeError.dockerNotRunning) {
            try await FFmpegProbe.probe(.docker(dockerURL: docker, image: "x"))
        }
    }

    @Test func missingImageIsReported() async throws {
        let docker = try FFmpegTestSupport.script(
            "echo \"Unable to find image 'nope:1' locally\" >&2; echo 'pull access denied for nope' >&2; exit 125")
        await #expect(throws: FFmpegProbeError.imageUnavailable("nope:1")) {
            try await FFmpegProbe.probe(.docker(dockerURL: docker, image: "nope:1"))
        }
    }

    @Test(.enabled(if: !FFmpegTestSupport.runners.isEmpty), arguments: FFmpegTestSupport.runners)
    func probesRealFFmpeg(_ runner: FFmpegRunner) async throws {
        let capabilities = try await FFmpegProbe.probe(runner)
        #expect(capabilities.version.hasPrefix("ffmpeg version"))
        #expect(capabilities.missing(for: try #require(StreamTarget("rtp://h:5004"))).isEmpty)
    }
}
