import Foundation
import Synchronization

/// How an FFmpeg forwarder ended.
public struct FFmpegExit: Equatable, Sendable {
    public let status: Int32
    /// FFmpeg's last error lines (at most 20), with the stream key and URL query hidden.
    public let lastErrorLines: [String]
    /// Whether `finish()` ended it (rather than FFmpeg exiting on its own, e.g. the destination failed).
    public let wasRequested: Bool
}

/// Pipes the encoder's fragmented MP4 into the installed FFmpeg, which copies it (`-c copy`, no re-encode) to
/// `target`.
///
/// When FFmpeg exits early (destination unreachable, wrong key) writes stop, `onExit` reports it once, and the other
/// outputs carry on. `SIGPIPE` is ignored process-wide, so writing to a dead FFmpeg can't kill the app. The actor
/// runs on its own serial queue, so a blocking pipe write never occupies the shared concurrency pool. A write that
/// stays blocked for `stallTimeout` (FFmpeg alive but the destination stopped reading) stops FFmpeg, so the
/// forwarder, and `finish`, never hang.
public actor FFmpegForwarder: SegmentConsumer {
    static let stallMessage = "The destination stopped accepting data"
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    private let queue = DispatchSerialQueue(label: "recording.ffmpeg-forwarder")
    private let process = Process()
    private let input = Pipe()
    private let log: FFmpegLog
    private var isWritable = true

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Launches FFmpeg. Throws when it can't be launched.
    public init(executableURL: URL, target: StreamTarget, stallTimeout: Duration = .seconds(10),
                onExit: @escaping @Sendable (FFmpegExit) -> Void) throws {
        _ = Self.ignoreSIGPIPE
        let log = FFmpegLog(target: target, onExit: onExit)
        self.log = log
        process.executableURL = executableURL
        process.arguments = ["-hide_banner", "-loglevel", "warning", "-f", "mp4", "-i", "pipe:0",
                             "-map", "0", "-c", "copy", "-f", target.format, target.url.absoluteString]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        let errorOutput = Pipe()
        process.standardError = errorOutput
        let errors = errorOutput.fileHandleForReading
        errors.readabilityHandler = { handle in
            log.collect(handle.availableData)
        }
        process.terminationHandler = { process in
            errors.readabilityHandler = nil
            log.collect(errors.readDataToEndOfFile())
            log.exited(status: process.terminationStatus)
        }
        try process.run()
        Task { [process] in
            while !log.hasExited {
                try? await Task.sleep(for: stallTimeout / 4)
                guard log.isWriteBlocked(longerThan: stallTimeout), process.isRunning else { continue }
                log.markStalled(Self.stallMessage)
                process.terminate()
            }
        }
    }

    public func receive(_ segment: MediaSegment) {
        guard isWritable, !log.hasExited else { return }
        log.setWriteStarted(.now)
        defer { log.setWriteStarted(nil) }
        do {
            try input.fileHandleForWriting.write(contentsOf: segment.data)
        } catch {
            isWritable = false
        }
    }

    /// Ends the input, waits up to 5 s for FFmpeg to finish, then stops it.
    public func finish() async {
        log.markRequested()
        isWritable = false
        try? input.fileHandleForWriting.close()
        let watchdog = Task { [process] in
            try await Task.sleep(for: .seconds(5))
            if process.isRunning { process.terminate() }
        }
        await log.waitForExit()
        watchdog.cancel()
    }
}

/// FFmpeg's error output and exit, collected from its pipe and termination handlers, and when the write in progress
/// started (for the stall check).
private final class FFmpegLog: Sendable {
    private static let maximumLines = 20

    private struct State {
        var lines = [String]()
        var partialLine = ""
        var wasRequested = false
        var stallNote: String?
        var writeStarted: ContinuousClock.Instant?
        var exit: FFmpegExit?
        var waiters = [CheckedContinuation<Void, Never>]()
    }

    private let target: StreamTarget
    private let onExit: @Sendable (FFmpegExit) -> Void
    private let state = Mutex(State())

    init(target: StreamTarget, onExit: @escaping @Sendable (FFmpegExit) -> Void) {
        self.target = target
        self.onExit = onExit
    }

    var hasExited: Bool {
        state.withLock { $0.exit != nil }
    }

    func markRequested() {
        state.withLock { $0.wasRequested = $0.exit == nil }
    }

    func setWriteStarted(_ instant: ContinuousClock.Instant?) {
        state.withLock { $0.writeStarted = instant }
    }

    func isWriteBlocked(longerThan limit: Duration) -> Bool {
        state.withLock { state in
            state.writeStarted.map { $0.duration(to: .now) > limit } ?? false
        }
    }

    func markStalled(_ note: String) {
        state.withLock { $0.stallNote = note }
    }

    func collect(_ data: Data) {
        guard !data.isEmpty else { return }
        let text = String(decoding: data, as: UTF8.self)
        state.withLock { state in
            var lines = (state.partialLine + text).components(separatedBy: "\n")
            state.partialLine = lines.removeLast()
            state.lines.append(contentsOf: lines.filter { !$0.isEmpty }.map(target.redact))
            state.lines = Array(state.lines.suffix(Self.maximumLines))
        }
    }

    func exited(status: Int32) {
        let (exit, waiters) = state.withLock { state in
            if !state.partialLine.isEmpty {
                state.lines.append(target.redact(state.partialLine))
                state.partialLine = ""
            }
            if let note = state.stallNote {
                state.lines.append(note)
            }
            let exit = FFmpegExit(status: status, lastErrorLines: Array(state.lines.suffix(Self.maximumLines)),
                                  wasRequested: state.wasRequested)
            state.exit = exit
            defer { state.waiters = [] }
            return (exit, state.waiters)
        }
        onExit(exit)
        waiters.forEach { $0.resume() }
    }

    func waitForExit() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let hasExited = state.withLock { state in
                if state.exit != nil { return true }
                state.waiters.append(continuation)
                return false
            }
            if hasExited { continuation.resume() }
        }
    }
}
