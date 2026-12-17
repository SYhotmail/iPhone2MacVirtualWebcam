//
//  RecordingController.swift
//  Cam2Mac
//

@preconcurrency import AVFAudio
import Combine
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
        /// Not started: FFmpeg or Docker isn't usable, or the URL is invalid.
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
/// `RecordingStatus` values.
nonisolated
final class RecordingController: @unchecked Sendable {
    private enum Phase {
        case idle
        case starting(generation: Int)
        case active(Session)
        /// No output could start for this phone stream; waits for the stream to end.
        case unavailable
    }

    private struct Session {
        let encoder: SegmentEncoder
        let hlsServer: HLSServer?
        let hlsDirectory: URL?
    }

    private static let settingsKey = "macRecordingSettings"

    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "recording.controller")
    private let phase = Mutex(Phase.idle)
    private let generation = Mutex(0)
    private let statusSubject = CurrentValueSubject<RecordingStatus, Never>(RecordingStatus())
    private let settingsLock: Mutex<RecordingSettings>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode(RecordingSettings.self, from: $0) }
        settingsLock = Mutex(saved ?? RecordingSettings())
    }

    var settings: RecordingSettings {
        get { settingsLock.withLock { $0 } }
        set {
            settingsLock.withLock { $0 = newValue }
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.settingsKey)
        }
    }

    var statusPublisher: AnyPublisher<RecordingStatus, Never> {
        statusSubject.removeDuplicates().eraseToAnyPublisher()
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
        let action: (encoder: SegmentEncoder?, startGeneration: Int?) = phase.withLock { phase in
            switch phase {
            case .active(let session):
                return (session.encoder, nil)
            case .starting, .unavailable:
                return (nil, nil)
            case .idle:
                guard settings.isEnabled else { return (nil, nil) }
                let next = generation.withLock { value in
                    value += 1
                    return value
                }
                phase = .starting(generation: next)
                return (nil, next)
            }
        }
        if let encoder = action.encoder {
            encoder.appendVideo(sampleBuffer)
        } else if let startGeneration = action.startGeneration {
            let settings = settings
            queue.async { [self] in startSession(generation: startGeneration, settings: settings) }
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
        statusSubject.send(RecordingStatus())
    }

    // MARK: - Queue-confined

    private func startSession(generation startGeneration: Int, settings: RecordingSettings) {
        var status = RecordingStatus()
        var consumers = [SegmentConsumer]()

        if settings.saveToFile {
            let url = Self.recordingsDirectory.appendingPathComponent(Self.fileName(for: Date()))
            do {
                let writer = try FileSegmentWriter(fileURL: url)
                writer.onError = { [weak self] error in
                    self?.reportFileError(error)
                }
                consumers.append(writer)
                status.fileURL = url
            } catch {
                status.error = "Can't save to \(url.deletingLastPathComponent().path): \(error.localizedDescription)"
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
                try server.start()
                consumers.append(writer)
                hlsServer = server
                hlsDirectory = directory
                status.isServingHLS = true
            } catch {
                status.error = "Can't serve HLS on port \(HLSServer.defaultPort): \(error.localizedDescription)"
            }
        }

        let session = Session(encoder: SegmentEncoder(consumers: consumers), hlsServer: hlsServer,
                              hlsDirectory: hlsDirectory)
        let isCurrent = phase.withLock { phase in
            guard case .starting(let current) = phase, current == startGeneration else { return false }
            phase = consumers.isEmpty ? .unavailable : .active(session)
            return true
        }
        guard isCurrent, !consumers.isEmpty else {
            // The stream ended while starting, or nothing could start: undo.
            hlsServer?.stop()
            if let hlsDirectory { try? FileManager.default.removeItem(at: hlsDirectory) }
            let emptyFile = isCurrent ? nil : status.fileURL
            Task {
                await session.encoder.finish()
                if let emptyFile { try? FileManager.default.removeItem(at: emptyFile) }
            }
            statusSubject.send(isCurrent ? status : RecordingStatus())
            return
        }
        statusSubject.send(status)
    }

    private func reportFileError(_ error: Error) {
        var failed = statusSubject.value
        failed.fileURL = nil
        failed.error = "Recording stopped: \(error.localizedDescription)"
        statusSubject.send(failed)
    }

    private static func fileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Cam2Mac-\(formatter.string(from: date)).mp4"
    }
}
