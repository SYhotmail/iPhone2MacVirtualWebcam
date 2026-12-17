import Foundation
@testable import Recording

/// The FFmpeg runners this machine has: an installed binary and/or Docker Desktop with the default image.
enum FFmpegTestSupport {
    static let runners: [FFmpegRunner] = {
        var runners = [FFmpegRunner]()
        if let binary = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) {
            runners.append(.executable(URL(fileURLWithPath: binary)))
        }
        let docker = "/usr/local/bin/docker"
        if FileManager.default.isExecutableFile(atPath: docker), succeeds(docker, ["info"]) {
            runners.append(.docker(dockerURL: URL(fileURLWithPath: docker), image: FFmpegRunner.defaultDockerImage))
        }
        return runners
    }()

    /// The address a runner's FFmpeg uses to reach this Mac.
    static func hostAddress(for runner: FFmpegRunner) -> String {
        if case .docker = runner { return "host.docker.internal" }
        return "127.0.0.1"
    }

    /// A temporary executable shell script.
    static func script(_ body: String) throws -> URL {
        let url = TestMedia.temporaryURL("fake-tool")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private static func succeeds(_ path: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

/// Collects UDP datagrams on a local port (POSIX socket; NWListener would split them per sender).
final class UDPCollector: @unchecked Sendable {
    let port: UInt16
    private let socketDescriptor: Int32
    private let lock = NSLock()
    private var received = [Data]()

    init() throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_ANY
        var chosenPort: UInt16 = 0
        for _ in 0..<20 {
            chosenPort = UInt16.random(in: 41_000...48_999)
            address.sin_port = chosenPort.bigEndian
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 { break }
        }
        socketDescriptor = descriptor
        port = chosenPort
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = recv(socketDescriptor, &buffer, buffer.count, 0)
                if count > 0 {
                    lock.lock()
                    received.append(Data(buffer[0..<count]))
                    lock.unlock()
                } else if count < 0, errno != EAGAIN, errno != EWOULDBLOCK {
                    return
                }
            }
        }
    }

    var datagrams: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func close() {
        Darwin.close(socketDescriptor)
    }
}
