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
/// `streamStarted()` marks a phone stream; its first effect-processed frame then starts a session when any output
/// is on: a `SegmentEncoder` feeding the enabled outputs. Frames arriving while the session starts, or after the
/// stream ended, are dropped. `streamEnded()` finishes the session. Settings changes apply from the next phone stream. Nothing here throws into the receiver: problems become
/// `RecordingStatus` values, delivered through `statusUpdates`.
nonisolated
final class RecordingController: Sendable {
    private enum Phase: Sendable {
        /// No phone stream.
        case idle
        /// A phone stream started; its first frame starts a session.
        case waiting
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

    /// Where Homebrew installs FFmpeg (Apple silicon, then Intel). The app's entitlements give the sandbox read-only
    /// access to these folders: a program picked in an open panel can be read but never run in the sandbox.
    static let ffmpegLocations = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    static let ffmpegNotInstalled = "Not installed: run `brew install ffmpeg`, then check again"

    static func installedFFmpeg() -> URL? {
        ffmpegLocations.first { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// The FFmpeg program to stream with.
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
            "FFmpeg isn't installed any more: run `brew install ffmpeg`"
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
            case .idle, .starting, .unavailable:
                return .drop
            case .waiting:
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

    /// A phone stream started (its first decoded frame is on the way).
    func streamStarted() {
        phase.withLock { phase in
            if case .idle = phase { phase = .waiting }
        }
    }

    /// The phone's stream ended: from now on frames are dropped; the returned task finishes the session, if any.
    @discardableResult
    func streamEnded() -> Task<Void, Never> {
        let ended: Session? = phase.withLock { phase in
            defer { phase = .idle }
            if case .active(let session) = phase { return session }
            return nil
        }
        guard let ended else { return Task {} }
        return Task {
            await Self.close(ended)
            publish(RecordingStatus())
        }
    }

    private func startSession(generation startGeneration: Int, settings: RecordingSettings) async {
        var newStatus = RecordingStatus()
        var consumers = [any SegmentConsumer]()

        // The slow part first (probing FFmpeg), so nothing is opened for a stream that ends meanwhile.
        var ffmpegLaunch: (executable: URL, target: StreamTarget)?
        if settings.streamWithFFmpeg {
            switch await prepareFFmpeg() {
            case .success(let launch): ffmpegLaunch = launch
            case .failure(let reason): newStatus.ffmpeg = .unavailable(reason.message)
            }
        }
        guard isStarting(startGeneration) else { return }

        if settings.saveToFile {
            let url = Self.newRecordingURL()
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
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("hls-\(UUID().uuidString)", isDirectory: true)
            do {
                let writer = try HLSPlaylistWriter(directory: directory)
                let server = HLSServer(directory: directory)
                try await server.start()
                consumers.append(writer)
                hlsServer = server
                hlsDirectory = directory
                newStatus.isServingHLS = true
            } catch {
                try? FileManager.default.removeItem(at: directory)
                newStatus.error = "Can't serve HLS on port \(HLSServer.defaultPort): \(error.localizedDescription)"
            }
        }

        if let ffmpegLaunch {
            let (forwarder, ffmpegStatus) = launchForwarder(ffmpegLaunch.executable, target: ffmpegLaunch.target)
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
        if isCurrent {
            publish(newStatus)
        }
        guard isCurrent, hasConsumers else {
            // The stream ended while starting (undo quietly: the status belongs to whatever came next), or nothing
            // could start.
            await Self.close(session)
            if !isCurrent, let emptyFile = newStatus.fileURL {
                try? FileManager.default.removeItem(at: emptyFile)
            }
            return
        }
    }

    private func isStarting(_ startGeneration: Int) -> Bool {
        phase.withLock { phase in
            if case .starting(let current) = phase { return current == startGeneration }
            return false
        }
    }

    private static func close(_ session: Session) async {
        await session.encoder.finish()
        session.hlsServer?.stop()
        if let directory = session.hlsDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private struct FFmpegUnavailable: Error {
        let message: String
    }

    /// Checks FFmpeg and the URL for a session.
    private func prepareFFmpeg() async -> Result<(executable: URL, target: StreamTarget), FFmpegUnavailable> {
        let (executable, target) = ffmpegSetup.withLock { ($0.executable, $0.target) }
        guard let executable else {
            return .failure(FFmpegUnavailable(message: Self.ffmpegNotInstalled))
        }
        guard let target else {
            return .failure(FFmpegUnavailable(message: "Enter an rtmp, rtmps, rtp, srt or udp URL"))
        }
        // The probe is cached per run: catch a binary removed or replaced since (e.g. by `brew upgrade`).
        let isThere = FileManager.default.fileExists(atPath: executable.path)
        let capabilities: FFmpegCapabilities
        do throws(FFmpegProbeError) {
            capabilities = try await probeFFmpeg(executable, refresh: !isThere)
        } catch {
            return .failure(FFmpegUnavailable(message: Self.describe(error)))
        }
        let missing = capabilities.missing(for: target)
        guard missing.isEmpty else {
            return .failure(FFmpegUnavailable(message: "This FFmpeg lacks \(missing.joined(separator: ", "))"))
        }
        return .success((executable, target))
    }

    private func launchForwarder(_ executable: URL, target: StreamTarget)
        -> (FFmpegForwarder?, RecordingStatus.FFmpegStatus) {
        do {
            let forwarder = try FFmpegForwarder(executableURL: executable, target: target) { [weak self] exit in
                guard !exit.wasRequested else { return }
                self?.updateStatus { status in
                    status.ffmpeg = .failed(exit.lastErrorLines.last ?? "FFmpeg exited with status \(exit.status)")
                }
            }
            return (forwarder, .streaming(target.redacted))
        } catch {
            probes.withLock { _ = $0.removeValue(forKey: executable) }
            return (nil, .unavailable(Self.describe(.notFound)))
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

    /// `Cam2Mac-<date>.mp4` in the recordings folder, numbered when a recording already has that name.
    private static func newRecordingURL() -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = "Cam2Mac-\(formatter.string(from: Date()))"
        var url = recordingsDirectory.appendingPathComponent("\(base).mp4")
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = recordingsDirectory.appendingPathComponent("\(base)-\(number).mp4")
            number += 1
        }
        return url
    }
}
