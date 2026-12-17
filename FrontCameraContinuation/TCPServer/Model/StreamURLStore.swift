//
//  StreamURLStore.swift
//  Cam2Mac
//

import Foundation
import Security

/// Keeps the FFmpeg stream URL in the Keychain: RTMP URLs usually carry the stream key.
nonisolated enum StreamURLStore {
    private static let service = "by.sy.TCPServer.ffmpeg-url"
    private static let account = "stream-url"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Replaces the stored URL; nil or empty removes it.
    static func save(_ url: String?) {
        SecItemDelete(query as CFDictionary)
        guard let url, !url.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(url.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            debugPrint("❌ Couldn't save the stream URL to the Keychain:", status)
        }
    }
}
