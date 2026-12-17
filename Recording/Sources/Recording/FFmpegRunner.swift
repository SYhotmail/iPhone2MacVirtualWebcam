import Foundation

/// How FFmpeg is run: the user's installed binary, or an FFmpeg image through Docker Desktop. FFmpeg only copies
/// already-encoded segments (`-c copy`), so a Linux build in Docker works as well as a native one.
public enum FFmpegRunner: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case executable(URL)
    case docker(dockerURL: URL, image: String)

    public static let defaultDockerImage = "jrottenberg/ffmpeg:9.1-alpine"
    /// The container name of the forwarder, so a container left by a crash can be removed.
    static let containerName = "cam2mac-ffmpeg"

    public var description: String {
        switch self {
        case .executable(let url): url.path
        case .docker(_, let image): "docker \(image)"
        }
    }

    /// The program to launch and its arguments for running FFmpeg with `ffmpegArguments`. `interactive` (the
    /// forwarder) keeps stdin open and names the container.
    public func launch(_ ffmpegArguments: [String], interactive: Bool) -> (executableURL: URL, arguments: [String]) {
        switch self {
        case .executable(let url):
            return (url, ffmpegArguments)
        case .docker(let dockerURL, let image):
            let options = interactive ? ["-i", "--name", Self.containerName] : []
            return (dockerURL, ["run", "--rm"] + options + [image] + ffmpegArguments)
        }
    }

    /// The program this runner needs: the FFmpeg binary or the `docker` command.
    var programURL: URL {
        switch self {
        case .executable(let url): url
        case .docker(let dockerURL, _): dockerURL
        }
    }

    /// Removes a forwarder container left behind (e.g. by a crash). Does nothing for an installed binary.
    public func removeLeftoverContainer() async {
        guard case .docker(let dockerURL, _) = self else { return }
        _ = await ProcessRunner.run(dockerURL, ["rm", "-f", Self.containerName], timeout: 15)
    }
}

/// Runs a program to completion and collects its output.
enum ProcessRunner {
    struct Result: Sendable {
        let status: Int32
        let output: String
        let errorOutput: String
    }

    /// nil when the program can't be launched. A program still running after `timeout` seconds is terminated.
    static func run(_ executableURL: URL, _ arguments: [String], timeout: TimeInterval) async -> Result? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                let output = Pipe()
                let errorOutput = Pipe()
                process.standardOutput = output
                process.standardError = errorOutput
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                let group = DispatchGroup()
                var outputData = Data()
                var errorData = Data()
                DispatchQueue.global().async(group: group) { outputData = output.fileHandleForReading.readDataToEndOfFile() }
                DispatchQueue.global().async(group: group) { errorData = errorOutput.fileHandleForReading.readDataToEndOfFile() }
                group.wait()
                process.waitUntilExit()
                timer.cancel()
                continuation.resume(returning: Result(status: process.terminationStatus,
                                                      output: String(decoding: outputData, as: UTF8.self),
                                                      errorOutput: String(decoding: errorData, as: UTF8.self)))
            }
        }
    }
}
