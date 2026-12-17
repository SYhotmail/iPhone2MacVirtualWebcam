import Foundation

/// Runs a program to completion and collects its output.
enum ProcessRunner {
    struct Result: Sendable {
        let status: Int32
        let output: String
        let errorOutput: String
    }

    /// nil when the program can't be launched. A program still running after `timeout` is terminated.
    static func run(_ executableURL: URL, _ arguments: [String], timeout: Duration) async -> Result? {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        let (exits, exit) = AsyncStream.makeStream(of: Int32.self)
        process.terminationHandler = { process in
            exit.yield(process.terminationStatus)
            exit.finish()
        }
        do {
            try process.run()
        } catch {
            return nil
        }
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            if process.isRunning { process.terminate() }
        }
        defer { watchdog.cancel() }
        async let outputText = readAll(output.fileHandleForReading)
        async let errorText = readAll(errorOutput.fileHandleForReading)
        var status: Int32 = -1
        for await value in exits {
            status = value
        }
        return Result(status: status, output: await outputText, errorOutput: await errorText)
    }

    private static func readAll(_ handle: FileHandle) async -> String {
        var data = Data()
        do {
            for try await byte in handle.bytes {
                data.append(byte)
            }
        } catch {}
        return String(decoding: data, as: UTF8.self)
    }
}
