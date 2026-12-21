import Foundation

/// What an FFmpeg build can do, from its `-version`, `-demuxers`, `-muxers` and `-protocols` listings.
public struct FFmpegCapabilities: Equatable, Sendable {
    /// The first line of `-version`, e.g. "ffmpeg version 9.1".
    public let version: String
    public let demuxers: Set<String>
    public let muxers: Set<String>
    /// Output protocols.
    public let protocols: Set<String>

    /// What's missing to forward to `target`, e.g. `["muxer rtp_mpegts"]`; empty when usable.
    public func missing(for target: StreamTarget) -> [String] {
        var missing = [String]()
        if !demuxers.contains("mov") { missing.append("demuxer mov") }
        if !muxers.contains(target.format) { missing.append("muxer \(target.format)") }
        for name in ["pipe", target.url.scheme?.lowercased() ?? ""] where !protocols.contains(name) {
            missing.append("protocol \(name)")
        }
        return missing
    }
}

public enum FFmpegProbeError: Error, Equatable, Sendable {
    /// The FFmpeg binary isn't there (moved, renamed, uninstalled).
    case notFound
    /// It ran but isn't a working FFmpeg; carries the last error line.
    case notRunnable(String)
}

public enum FFmpegProbe {
    /// Runs the installed FFmpeg's listings.
    public static func probe(executableURL: URL) async throws(FFmpegProbeError) -> FFmpegCapabilities {
        // Existence only: inside the sandbox a picked folder's files can report "not executable" yet run.
        guard FileManager.default.fileExists(atPath: executableURL.path) else { throw .notFound }
        var listings = [String]()
        for option in ["-version", "-demuxers", "-muxers", "-protocols"] {
            let result: ProcessRunner.Result
            do {
                result = try await ProcessRunner.run(executableURL, ["-hide_banner", option], timeout: .seconds(120))
            } catch {
                throw .notRunnable("Can't launch \(executableURL.path): \(error.localizedDescription)")
            }
            guard result.status == 0 else {
                throw .notRunnable(result.errorOutput.split(separator: "\n").last.map(String.init)
                    ?? "exit status \(result.status)")
            }
            listings.append(result.output)
        }
        guard listings[0].hasPrefix("ffmpeg version") else {
            throw .notRunnable(listings[0].split(separator: "\n").first.map(String.init) ?? "Not FFmpeg")
        }
        return parse(version: listings[0], demuxers: listings[1], muxers: listings[2], protocols: listings[3])
    }

    public static func parse(version: String, demuxers: String, muxers: String, protocols: String) -> FFmpegCapabilities {
        let versionLine = version.split(separator: "\n").first.map(String.init) ?? ""
        let shortVersion = versionLine.range(of: " Copyright").map { String(versionLine[..<$0.lowerBound]) } ?? versionLine
        return FFmpegCapabilities(version: shortVersion, demuxers: formats(demuxers), muxers: formats(muxers),
                                  protocols: outputProtocols(protocols))
    }

    /// Names from a `-demuxers`/`-muxers` table: rows after the `---` line, `<flags> <name[,name…]> <description>`.
    private static func formats(_ listing: String) -> Set<String> {
        var names = Set<String>()
        var inTable = false
        for line in listing.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            if fields.first == "---" {
                inTable = true
            } else if inTable, fields.count >= 2 {
                names.formUnion(fields[1].split(separator: ",").map(String.init))
            }
        }
        return names
    }

    private static func outputProtocols(_ listing: String) -> Set<String> {
        var names = Set<String>()
        var inOutput = false
        for line in listing.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix(":") {
                inOutput = trimmed == "Output:"
            } else if inOutput, !trimmed.isEmpty {
                names.insert(trimmed)
            }
        }
        return names
    }
}
