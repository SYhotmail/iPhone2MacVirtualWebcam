//
//  FFmpegLocationStore.swift
//  Cam2Mac
//

import Foundation

/// Remembers where FFmpeg is, as a read-only security-scoped bookmark: the sandboxed app may only run a program
/// outside its container once the user picked it in an open panel.
///
/// The user picks the Homebrew folder (`/opt/homebrew`, or `/usr/local` on Intel Macs), not the ffmpeg file:
/// Homebrew's ffmpeg loads its libraries from elsewhere in that folder, and a grant for the file alone leaves
/// them blocked ("Library not loaded … file system sandbox blocked open()"). A self-contained (static) ffmpeg
/// file can be picked directly.
nonisolated enum FFmpegLocationStore {
    static let defaultsKey = "macFFmpegBookmark"

    /// The ffmpeg program in a chosen folder (`bin/ffmpeg`, or `ffmpeg`), or the chosen file itself.
    static func executable(in location: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: location.path, isDirectory: &isDirectory) else { return nil }
        let candidates = isDirectory.boolValue
            ? [location.appendingPathComponent("bin/ffmpeg"), location.appendingPathComponent("ffmpeg")]
            : [location]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func save(_ location: URL, defaults: UserDefaults = .standard) throws {
        let bookmark = try location.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                 includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: defaultsKey)
    }

    /// The ffmpeg program at the chosen location, with access started (for the app's lifetime); nil when nothing
    /// was chosen, the location is gone, or it holds no ffmpeg any more.
    static func resolve(defaults: UserDefaults = .standard) -> URL? {
        guard let bookmark = defaults.data(forKey: defaultsKey) else { return nil }
        var isStale = false
        guard let location = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil,
                                      bookmarkDataIsStale: &isStale) else {
            return nil
        }
        _ = location.startAccessingSecurityScopedResource()
        if isStale {
            try? save(location, defaults: defaults)
        }
        return executable(in: location)
    }
}
