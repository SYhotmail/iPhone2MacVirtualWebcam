import Foundation
import Testing
@testable import Recording

@Suite("Stream target")
struct StreamTargetTests {
    @Test func rtmpUsesFLV() throws {
        let target = try #require(StreamTarget("rtmp://a.rtmp.youtube.com/live2/abcd-1234"))
        #expect(target.format == "flv")
        #expect(target.url.absoluteString == "rtmp://a.rtmp.youtube.com/live2/abcd-1234")
    }

    @Test func rtmpsUsesFLV() throws {
        #expect(try #require(StreamTarget("rtmps://live-api-s.facebook.com:443/rtmp/KEY")).format == "flv")
    }

    @Test func rtpUsesRTPMPEGTS() throws {
        #expect(try #require(StreamTarget("rtp://192.168.1.5:5004")).format == "rtp_mpegts")
    }

    @Test(arguments: ["srt://192.168.1.5:9000", "udp://239.0.0.1:1234"])
    func srtAndUDPUseMPEGTS(_ string: String) throws {
        #expect(try #require(StreamTarget(string)).format == "mpegts")
    }

    @Test func udpSendsWholeTransportStreamPackets() throws {
        #expect(try #require(StreamTarget("udp://239.0.0.1:1234")).url.absoluteString == "udp://239.0.0.1:1234?pkt_size=1316")
        #expect(try #require(StreamTarget("udp://10.0.0.2:1234?pkt_size=188")).url.absoluteString
            == "udp://10.0.0.2:1234?pkt_size=188")
    }

    @Test func httpIsRejected() {
        #expect(StreamTarget("http://example.com/live") == nil)
    }

    @Test(arguments: ["", "not a url", "rtmp://", "  rtmp:// x"])
    func garbageIsRejected(_ string: String) {
        #expect(StreamTarget(string) == nil)
    }

    @Test func surroundingWhitespaceIsTrimmed() throws {
        #expect(try #require(StreamTarget("  rtp://10.0.0.2:5004\n")).url.absoluteString == "rtp://10.0.0.2:5004")
    }

    @Test func redactedHidesKey() throws {
        let target = try #require(StreamTarget("rtmp://a.rtmp.youtube.com/live2/abcd-1234"))
        #expect(target.redacted == "rtmp://a.rtmp.youtube.com/live2/****")
    }

    @Test func redactedHidesQuery() throws {
        let target = try #require(StreamTarget("srt://10.0.0.2:9000?passphrase=secret"))
        #expect(target.redacted == "srt://10.0.0.2:9000?****")
    }

    @Test func redactedKeepsRTPAddress() throws {
        #expect(try #require(StreamTarget("rtp://10.0.0.2:5004")).redacted == "rtp://10.0.0.2:5004")
    }
}
