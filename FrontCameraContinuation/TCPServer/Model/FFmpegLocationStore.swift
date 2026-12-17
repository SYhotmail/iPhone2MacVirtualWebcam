//
//  FFmpegLocationStore.swift
//  Cam2Mac
//

import Foundation

/// Remembers the FFmpeg program the user chose, as a security-scoped bookmark: the sandboxed app may only run a
/// program outside its container once the user picked it in an open panel.
nonisolated enum FFmpegLocationStore {
    static let defaultsKey = "macFFmpegBookmark"

    static func save(_ url: URL, defaults: UserDefaults = .standard) throws {
        let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                            includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: defaultsKey)
    }

    /// The chosen program with access started (for the app's lifetime), or nil when none was chosen or it's gone.
    static func resolve(defaults: UserDefaults = .standard) -> URL? {
        guard let bookmark = defaults.data(forKey: defaultsKey) else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil,
                                 bookmarkDataIsStale: &isStale) else {
            return nil
        }
        _ = url.startAccessingSecurityScopedResource()
        if isStale {
            try? save(url, defaults: defaults)
        }
        return url
    }
}
