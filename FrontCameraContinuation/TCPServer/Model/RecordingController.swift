//
//  RecordingController.swift
//  Cam2Mac
//

@preconcurrency import AVFAudio
import CoreMedia
import Foundation
import Recording
import Synchronization
import SystemConfiguration

/// What the recording outputs are doing for the current phone stream.
nonisolated
struct RecordingStatus: Equatable, Sendable {
    enum FFmpegStatus: Equatable, Sendable {
        /// Pushing to the (redacted) URL.
        case streaming(String)
        /// Not started: FFmpeg isn't chosen or usable, or the URL is invalid.
        case unavailable(String)
        /// Started, then FFmpeg exited.
        case failed(String)
    }

    /// The MP4 being written.
    var fileURL: URL?
    var isServingHLS = false
    var ffmpeg: FFmpegStatus?
    /// The last problem with the file or HLS output.
    var error: String?

    var isActive: Bool {
        fileURL != nil || isServingHLS || {
            if case .streaming = ffmpeg { return true }
            return false
        }()
    }
}

/// Records and streams the phone, one session per phone stream.
///
/// The first effect-processed frame of a stream starts a session when any output is on: a `SegmentEncoder`
/// feeding the enabled outputs. Frames arriving while the session starts are dropped. `streamEnded()` finishes
/// it. Settings changes apply from the next phone stream. Nothing here throws into the receiver: problems become
/// `RecordingStatus` values, delivered through `statusUpdates`.
nonisolated
final class RecordingController: Sendable {
    private enum Phase: Sendable {
        case idle
        case starting(generation: Int)
        case active(Session)
        /// No output could start for this phone stream; waits for the stream to end.
        case unavailable
    }

    private struct Session: Sendable {
        let encoder: SegmentEncoder
        let hlsServer: HLSServer?
        let hlsDirectory: URL?
    }

    /// The latest status first, then every change. One subscriber (the view model).
    let statusUpdates: AsyncStream<RecordingStatus>
    private let statusContinuation: AsyncStream<RecordingStatus>.Continuation
    private let status = Mutex(RecordingStatus())
    private let phase = Mutex(Phase.idle)
    private let generation = Mutex(0)
    private let currentSettings: Mutex<RecordingSettings>
    private let ffmpegSetup = Mutex<(executable: URL?, target: StreamTarget?)>((nil, nil))
    /// Probe results per FFmpeg program, for this app run.
    private let probes = Mutex([URL: FFmpegCapabilities]())

    init(settings: RecordingSettings = RecordingSettings()) {
        currentSettings = Mutex(settings)
        (statusUpdates, statusContinuation) = AsyncStream.makeStream(of: RecordingStatus.self,
                                                                     bufferingPolicy: .bufferingNewest(1))
        statusContinuation.yield(RecordingStatus())
    }

    var settings: RecordingSettings {
        get { currentSettings.withLock { $0 } }
        set { currentSettings.withLock { $0 = newValue } }
    }

    /// The FFmpeg program to stream with (already accessible to the sandbox).
    var ffmpegExecutable: URL? {
        get { ffmpegSetup.withLock { $0.executable } }
        set { ffmpegSetup.withLock { $0.executable = newValue } }
    }

    /// Where FFmpeg streams to; nil when the URL is missing or unsupported.
    var streamTarget: StreamTarget? {
        get { ffmpegSetup.withLock { $0.target } }
        set { ffmpegSetup.withLock { $0.target = newValue } }
    }

    /// What `executable` can do, probed once per app run unless `refresh`.
    func probeFFmpeg(_ executable: URL, refresh: Bool = false) async throws(FFmpegProbeError) -> FFmpegCapabilities {
        if !refresh, let cached = probes.withLock({ $0[executable] }) {
            return cached
        }
        let capabilities = try await FFmpegProbe.probe(executableURL: executable)
        probes.withLock { $0[executable] = capabilities }
        return capabilities
    }

    static func describe(_ error: FFmpegProbeError) -> String {
        switch error {
        case .notFound:
            "FFmpeg isn't where it was: choose it again"
        case .notRunnable(let line):
            "FFmpeg doesn't run: \(line)"
        }
    }

    /// Where the HLS stream is served, by this Mac's Bonjour name.
    var hlsURL: String {
        let host = SCDynamicStoreCopyLocalHostName(nil).map { "\($0 as String).local" } ?? "localhost"
        return "http://\(host):\(HLSServer.defaultPort)/\(HLSPlaylistWriter.playlistName)"
    }

    /// The folder recordings are saved to: `~/Movies/Cam2Mac`.
    static var recordingsDirectory: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        return movies.appendingPathComponent("Cam2Mac", isDirectory: true)
    }

    /// An effect-processed frame (the one the virtual camera gets).
    func videoFrame(_ sampleBuffer: CMSampleBuffer) {
        enum Action { case append(SegmentEncoder), start(Int), drop }
        let action: Action = phase.withLock { phase in
            switch phase {
            case .active(let session):
                return .append(session.encoder)
            case .starting, .unavailable:
                return .drop
            case .idle:
                guard settings.isEnabled else { return .drop }
                let next = generation.withLock { value in
                    value += 1
                    return value
                }
                phase = .starting(generation: next)
                return .start(next)
            }
        }
        switch action {
        case .append(let encoder):
            encoder.appendVideo(sampleBuffer)
        case .start(let startGeneration):
            let settings = settings
            Task { await startSession(generation: startGeneration, settings: settings) }
        case .drop:
            break
        }
    }

    /// Decoded phone audio.
    func audio(_ buffer: AVAudioPCMBuffer) {
        if case .active(let session) = phase.withLock({ $0 }) {
            session.encoder.appendAudio(buffer)
        }
    }

    /// The phone's stream ended: finishes the session, if any.
    func streamEnded() async {
        let ended: Session? = phase.withLock { phase in
            defer { phase = .idle }
            if case .active(let session) = phase { return session }
            return nil
        }
        guard let ended else { return }
        await ended.encoder.finish()
        ended.hlsServer?.stop()
        if let directory = ended.hlsDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
        publish(RecordingStatus())
    }

    private func startSession(generation startGeneration: Int, settings: RecordingSettings) async {
        var newStatus = RecordingStatus()
        var consumers = [any SegmentConsumer]()

        if settings.saveToFile {
            let url = Self.recordingsDirectory.appendingPathComponent(Self.fileName(for: Date()))
            do {
                consumers.append(try FileSegmentWriter(fileURL: url) { [weak self] error in
                    self?.reportFileError(error)
                })
                newStatus.fileURL = url
            } catch {
                newStatus.error = "Can't save to \(url.deletingLastPathComponent().path): \(error.localizedDescription)"
            }
        }

        var hlsServer: HLSServer?
        var hlsDirectory: URL?
        if settings.serveHLS {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hls", isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            do {
                let writer = try HLSPlaylistWriter(directory: directory)
                let server = HLSServer(directory: directory)
                try await server.start()
                consumers.append(writer)
                hlsServer = server
                hlsDirectory = directory
                newStatus.isServingHLS = true
            } catch {
                newStatus.error = "Can't serve HLS on port \(HLSServer.defaultPort): \(error.localizedDescription)"
            }
        }

        if settings.streamWithFFmpeg {
            let (forwarder, ffmpegStatus) = await makeForwarder()
            if let forwarder {
                consumers.append(forwarder)
            }
            newStatus.ffmpeg = ffmpegStatus
        }

        let session = Session(encoder: SegmentEncoder(consumers: consumers), hlsServer: hlsServer,
                              hlsDirectory: hlsDirectory)
        let hasConsumers = !consumers.isEmpty
        let isCurrent = phase.withLock { phase in
            guard case .starting(let current) = phase, current == startGeneration else { return false }
            phase = hasConsumers ? .active(session) : .unavailable
            return true
        }
        guard isCurrent, hasConsumers else {
            // The stream ended while starting, or nothing could start: undo.
            hlsServer?.stop()
            if let hlsDirectory { try? FileManager.default.removeItem(at: hlsDirectory) }
            await session.encoder.finish()
            if !isCurrent, let emptyFile = newStatus.fileURL {
                try? FileManager.default.removeItem(at: emptyFile)
            }
            publish(isCurrent ? newStatus : RecordingStatus())
            return
        }
        publish(newStatus)
    }

    private func makeForwarder() async -> (FFmpegForwarder?, RecordingStatus.FFmpegStatus) {
        let (executable, target) = ffmpegSetup.withLock { ($0.executable, $0.target) }
        guard let executable else {
            return (nil, .unavailable("Choose the FFmpeg program first"))
        }
        guard let target else {
            return (nil, .unavailable("Enter an rtmp, rtmps, rtp, srt or udp URL"))
        }
        let capabilities: FFmpegCapabilities
        do {
            capabilities = try await probeFFmpeg(executable)
        } catch {
            return (nil, .unavailable(Self.describe(error)))
        }
        let missing = capabilities.missing(for: target)
        guard missing.isEmpty else {
            return (nil, .unavailable("This FFmpeg lacks \(missing.joined(separator: ", "))"))
        }
        do {
            let forwarder = try FFmpegForwarder(executableURL: executable, target: target) { [weak self] exit in
                guard !exit.wasRequested else { return }
                self?.updateStatus { status in
                    status.ffmpeg = .failed(exit.lastErrorLines.last ?? "FFmpeg exited with status \(exit.status)")
                }
            }
            return (forwarder, .streaming(target.redacted))
        } catch {
            return (nil, .unavailable("Can't start FFmpeg: \(error.localizedDescription)"))
        }
    }

    private func reportFileError(_ error: any Error) {
        updateStatus { status in
            status.fileURL = nil
            status.error = "Recording stopped: \(error.localizedDescription)"
        }
    }

    private func publish(_ newStatus: RecordingStatus) {
        updateStatus { $0 = newStatus }
    }

    private func updateStatus(_ change: (inout RecordingStatus) -> Void) {
        status.withLock { status in
            change(&status)
            statusContinuation.yield(status)
        }
    }

    private static func fileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Cam2Mac-\(formatter.string(from: date)).mp4"
    }
}
