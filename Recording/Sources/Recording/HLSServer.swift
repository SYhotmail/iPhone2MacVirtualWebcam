import Foundation
import Network
import os

/// A minimal HTTP/1.1 server for the HLS folder: `GET /<file>` for files directly in `directory`, one response per
/// connection. Serves the local network only (no TLS, no authentication), like any LAN media server.
public final class HLSServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 8080
    private static let maximumRequestSize = 16 * 1024
    private static let contentTypes = [
        "m3u8": "application/vnd.apple.mpegurl",
        "m4s": "video/iso.segment",
        "mp4": "video/mp4",
    ]

    public let directory: URL
    public let port: UInt16
    private let queue = DispatchQueue(label: "recording.hls-server")
    private let listener = OSAllocatedUnfairLock<NWListener?>(initialState: nil)

    public init(directory: URL, port: UInt16 = HLSServer.defaultPort) {
        self.directory = directory
        self.port = port
    }

    public enum StartError: Error {
        case invalidPort
        case failed(NWError)
        case timedOut
    }

    /// Starts listening; throws when the port can't be used (e.g. it is busy).
    public func start() throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw StartError.invalidPort }
        let listener = try NWListener(using: .tcp, on: endpointPort)
        let result = OSAllocatedUnfairLock<Result<Void, StartError>?>(initialState: nil)
        let started = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                result.withLock { $0 = $0 ?? .success(()) }
                started.signal()
            case .failed(let error), .waiting(let error):
                result.withLock { $0 = $0 ?? .failure(.failed(error)) }
                started.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }
        listener.start(queue: queue)
        _ = started.wait(timeout: .now() + 2)
        switch result.withLock({ $0 }) {
        case .success:
            self.listener.withLock { $0 = listener }
        case .failure(let error):
            listener.cancel()
            throw error
        case nil:
            listener.cancel()
            throw StartError.timedOut
        }
    }

    public func stop() {
        listener.withLock { listener in
            listener?.cancel()
            listener = nil
        }
    }

    // MARK: - Connections

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffered: Data())
    }

    /// Accumulates until the end of the request headers (a request may arrive in several reads).
    private func receiveRequest(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumRequestSize) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var request = buffered
            if let data { request.append(data) }
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                respond(to: request[..<end.lowerBound], on: connection)
            } else if error != nil || isComplete || request.count > Self.maximumRequestSize {
                connection.cancel()
            } else {
                receiveRequest(on: connection, buffered: request)
            }
        }
    }

    private func respond(to header: Data, on connection: NWConnection) {
        let requestLine = String(decoding: header, as: UTF8.self).split(separator: "\r\n").first ?? ""
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            return send(status: "405 Method Not Allowed", type: "text/plain", body: Data(), on: connection)
        }
        guard let body = file(forPath: String(parts[1])) else {
            return send(status: "404 Not Found", type: "text/plain", body: Data(), on: connection)
        }
        send(status: "200 OK", type: body.type, body: body.data, on: connection)
    }

    /// Only plain names of files directly in `directory`, with a known media type.
    private func file(forPath path: String) -> (data: Data, type: String)? {
        let rawName = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        guard rawName.hasPrefix("/"),
              let name = String(rawName.dropFirst()).removingPercentEncoding,
              !name.isEmpty, !name.contains("/"), !name.contains(".."), !name.contains("\\"),
              let type = Self.contentTypes[(name as NSString).pathExtension.lowercased()],
              let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else {
            return nil
        }
        return (data, type)
    }

    private func send(status: String, type: String, body: Data, on connection: NWConnection) {
        let header = """
        HTTP/1.1 \(status)\r
        Content-Type: \(type)\r
        Content-Length: \(body.count)\r
        Cache-Control: no-cache\r
        Access-Control-Allow-Origin: *\r
        Connection: close\r
        \r

        """
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
