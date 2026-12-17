import Foundation
import os

/// How an FFmpeg forwarder ended.
public struct FFmpegExit: Equatable, Sendable {
    public let status: Int32
    /// FFmpeg's last error lines (at most 20), with the stream key and URL query hidden.
    public let lastErrorLines: [String]
    /// Whether `finish()` ended it (rather than FFmpeg exiting on its own, e.g. the destination failed).
    public let wasRequested: Bool
}

/// Pipes the encoder's fragmented MP4 into FFmpeg, which copies it (`-c copy`, no re-encode) to `target`.
///
/// Writes happen on the forwarder's own queue. When FFmpeg exits early (destination unreachable, wrong key) writes
/// stop, `onExit` reports it once, and the other outputs carry on. `SIGPIPE` is ignored process-wide, so writing to a
/// dead FFmpeg can't kill the app.
public final class FFmpegForwarder: SegmentConsumer, @unchecked Sendable {
    private static let maximumErrorLines = 20
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    private let runner: FFmpegRunner
    private let target: StreamTarget
    private let process = Process()
    private let input = Pipe()
    private let errorOutput = Pipe()
    private let queue = DispatchQueue(label: "recording.ffmpeg-forwarder")
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onExit: @Sendable (FFmpegExit) -> Void
    // Confined to `queue`.
    private var isWritable = true

    private struct State {
        var errorLines = [String]()
        var partialLine = ""
        var wasRequested = false
        var exit: FFmpegExit?
        var exitWaiters = [CheckedContinuation<Void, Never>]()
    }

    /// Launches FFmpeg. Throws when it can't be launched.
    public init(runner: FFmpegRunner, target: StreamTarget,
                onExit: @escaping @Sendable (FFmpegExit) -> Void) async throws {
        _ = Self.ignoreSIGPIPE
        self.runner = runner
        self.target = target
        self.onExit = onExit
        await runner.removeLeftoverContainer()

        let arguments = ["-hide_banner", "-loglevel", "warning", "-f", "mp4", "-i", "pipe:0",
                         "-map", "0", "-c", "copy", "-f", target.format, target.url.absoluteString]
        let launch = runner.launch(arguments, interactive: true)
        process.executableURL = launch.executableURL
        process.arguments = launch.arguments
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorOutput
        errorOutput.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.collectErrors(handle.availableData)
        }
        process.terminationHandler = { [weak self] process in
            self?.handleTermination(status: process.terminationStatus)
        }
        try process.run()
    }

    public func receive(_ segment: MediaSegment) {
        queue.async { [self] in
            guard isWritable else { return }
            do {
                try input.fileHandleForWriting.write(contentsOf: segment.data)
            } catch {
                isWritable = false
            }
        }
    }

    /// Ends the input, waits up to 5 s for FFmpeg to finish, then stops it.
    public func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                state.withLock { $0.wasRequested = $0.exit == nil }
                isWritable = false
                try? input.fileHandleForWriting.close()
                continuation.resume()
            }
        }
        let stopper = Task { [process] in
            try? await Task.sleep(for: .seconds(5))
            if process.isRunning { process.terminate() }
        }
        await waitForExit()
        stopper.cancel()
        await runner.removeLeftoverContainer()
    }

    private func waitForExit() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let hasExited = state.withLock { state in
                if state.exit != nil { return true }
                state.exitWaiters.append(continuation)
                return false
            }
            if hasExited { continuation.resume() }
        }
    }

    private func collectErrors(_ data: Data) {
        guard !data.isEmpty else { return }
        let text = String(decoding: data, as: UTF8.self)
        state.withLock { state in
            var lines = (state.partialLine + text).components(separatedBy: "\n")
            state.partialLine = lines.removeLast()
            state.errorLines.append(contentsOf: lines.filter { !$0.isEmpty }.map(target.redact))
            state.errorLines = Array(state.errorLines.suffix(Self.maximumErrorLines))
        }
    }

    private func handleTermination(status: Int32) {
        errorOutput.fileHandleForReading.readabilityHandler = nil
        collectErrors(errorOutput.fileHandleForReading.readDataToEndOfFile())
        let (exit, waiters) = state.withLock { state in
            if !state.partialLine.isEmpty {
                state.errorLines.append(target.redact(state.partialLine))
                state.partialLine = ""
            }
            let exit = FFmpegExit(status: status, lastErrorLines: Array(state.errorLines.suffix(Self.maximumErrorLines)),
                                  wasRequested: state.wasRequested)
            state.exit = exit
            defer { state.exitWaiters = [] }
            return (exit, state.exitWaiters)
        }
        queue.async { [self] in isWritable = false }
        onExit(exit)
        waiters.forEach { $0.resume() }
    }
}
