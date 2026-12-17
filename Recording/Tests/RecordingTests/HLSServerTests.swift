import Foundation
import Testing
@testable import Recording

@Suite("HLS server", .serialized)
struct HLSServerTests {
    private let port = UInt16.random(in: 41_000...48_999)

    private func serve(_ files: [String: Data]) async throws -> (HLSServer, URL) {
        let directory = TestMedia.temporaryURL("served")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, data) in files {
            try data.write(to: directory.appendingPathComponent(name))
        }
        let server = HLSServer(directory: directory, port: port)
        try await server.start()
        return (server, directory)
    }

    private func request(_ path: String, method: String = "GET") async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, response as! HTTPURLResponse)
    }

    @Test func servesPlaylistWithType() async throws {
        let (server, _) = try await serve(["live.m3u8": Data("#EXTM3U\n".utf8)])
        defer { server.stop() }
        let (data, response) = try await request("/live.m3u8")
        #expect(response.statusCode == 200)
        #expect(response.value(forHTTPHeaderField: "Content-Type") == "application/vnd.apple.mpegurl")
        #expect(response.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
        #expect(data == Data("#EXTM3U\n".utf8))
    }

    @Test func servesSegmentWithType() async throws {
        let body = Data((0..<200_000).map { UInt8($0 % 251) })
        let (server, _) = try await serve(["segment-3.m4s": body, "init.mp4": Data([1])])
        defer { server.stop() }
        let (data, response) = try await request("/segment-3.m4s")
        #expect(response.value(forHTTPHeaderField: "Content-Type") == "video/iso.segment")
        #expect(data == body)
        let (_, initResponse) = try await request("/init.mp4")
        #expect(initResponse.value(forHTTPHeaderField: "Content-Type") == "video/mp4")
    }

    @Test func missingFileIs404() async throws {
        let (server, _) = try await serve([:])
        defer { server.stop() }
        #expect(try await request("/live.m3u8").1.statusCode == 404)
    }

    @Test func pathTraversalIs404() async throws {
        let (server, directory) = try await serve([:])
        defer { server.stop() }
        try Data("secret".utf8).write(to: directory.deletingLastPathComponent().appendingPathComponent("secret"))
        #expect(try await request("/..%2Fsecret").1.statusCode == 404)
    }

    @Test func postIs405() async throws {
        let (server, _) = try await serve(["live.m3u8": Data()])
        defer { server.stop() }
        #expect(try await request("/live.m3u8", method: "POST").1.statusCode == 405)
    }

    @Test func startOnBusyPortThrows() async throws {
        let (server, directory) = try await serve([:])
        defer { server.stop() }
        await #expect(throws: (any Error).self) {
            try await HLSServer(directory: directory, port: port).start()
        }
    }
}
