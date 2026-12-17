import Foundation
import Synchronization
@testable import Recording

/// FFmpeg executables to test with: an installed binary, and/or Docker Desktop's FFmpeg behind a wrapper script
/// that takes FFmpeg's arguments (the app itself only runs an installed binary).
enum FFmpegTestSupport {
    static let dockerImage = "jrottenberg/ffmpeg:9.1-alpine"

    static let executables: [URL] = {
        var executables = [URL]()
        if let binary = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) {
            executables.append(URL(fileURLWithPath: binary))
        }
        let docker = "/usr/local/bin/docker"
        if FileManager.default.isExecutableFile(atPath: docker), succeeds(docker, ["info"]),
           let wrapper = try? script("exec \(docker) run --rm -i \(dockerImage) \"$@\"", name: "docker-ffmpeg") {
            executables.append(wrapper)
        }
        return executables
    }()

    /// The address an executable's FFmpeg uses to reach this Mac (Docker's containers see it elsewhere).
    static func hostAddress(for executable: URL) -> String {
        executable.lastPathComponent == "docker-ffmpeg" ? "host.docker.internal" : "127.0.0.1"
    }

    /// A temporary executable shell script.
    static func script(_ body: String, name: String = "fake-tool") throws -> URL {
        let url = TestMedia.temporaryURL(name)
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
final class UDPCollector: Sendable {
    let port: UInt16
    private let socketDescriptor: Int32
    private let received = Mutex([Data]())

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
                    let datagram = Data(buffer[0..<count])
                    received.withLock { $0.append(datagram) }
                } else if count < 0, errno != EAGAIN, errno != EWOULDBLOCK {
                    return
                }
            }
        }
    }

    var datagrams: [Data] {
        received.withLock { $0 }
    }

    func close() {
        Darwin.close(socketDescriptor)
    }
}
