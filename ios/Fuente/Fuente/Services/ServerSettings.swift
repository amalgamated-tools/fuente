//
//  ServerSettings.swift
//  Fuente
//
//  Where the Fuente server lives and the API token it expects. The address
//  is kept in UserDefaults; the token is a secret, so it goes in the
//  Keychain.
//

import Combine
import Foundation
import Security

struct ServerConfig: Equatable {
    let serverURL: URL
    // Empty when the server runs with FUENTE_AUTH_DISABLED=true.
    let apiToken: String

    var streamEndpoint: URL {
        serverURL.appending(path: "api/v1/tracks/stream")
    }
}

enum ServerSettingsError: LocalizedError, Equatable {
    case notConfigured
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Set your server address in Settings."
        case .invalidURL:
            return "Enter a server address like https://fuente.example.com or http://192.168.1.10:8080."
        }
    }
}

protocol TokenStore {
    func read() -> String?
    func write(_ token: String?) throws
}

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)

    var errorDescription: String? {
        if case .unexpectedStatus(let status) = self {
            return "Couldn't save the API token to the Keychain (\(status))."
        }
        return nil
    }
}

struct KeychainTokenStore: TokenStore {
    var service = (Bundle.main.bundleIdentifier ?? "com.fuente") + ".server"
    var account = "api-token"

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func read() -> String? {
        var query = self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ token: String?) throws {
        guard let token, !token.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.unexpectedStatus(status)
            }
            return
        }

        // Update in place rather than delete-then-add, so a failed write
        // leaves the previous token intact.
        let data = Data(token.utf8)
        let updateStatus = SecItemUpdate(query as CFDictionary,
                                         [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var attributes = query
        attributes[kSecValueData as String] = data
        // Readable after first unlock so background sync can use it later;
        // never migrates to another device through backups.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }
}

final class ServerSettings: ObservableObject {
    private static let serverURLKey = "serverURL"

    @Published private(set) var serverURLString: String
    @Published private(set) var hasToken: Bool

    private let defaults: UserDefaults
    private let tokens: any TokenStore
    private var cachedToken: String?

    convenience init() {
        self.init(defaults: .standard, tokens: KeychainTokenStore())
    }

    init(defaults: UserDefaults, tokens: any TokenStore) {
        self.defaults = defaults
        self.tokens = tokens
        self.serverURLString = defaults.string(forKey: Self.serverURLKey) ?? Self.defaultServerURL
        self.cachedToken = tokens.read()
        self.hasToken = !(cachedToken ?? "").isEmpty
    }

    // The Simulator shares the Mac's network, so a local server is the
    // obvious default there. A device has no sensible default.
    static var defaultServerURL: String {
        #if DEBUG && targetEnvironment(simulator)
        return "http://127.0.0.1:8080"
        #else
        return ""
        #endif
    }

    // Saves the address and, when `token` isn't nil, replaces the token. An
    // empty token removes it.
    func save(serverURL: String, token: String?) throws {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, Self.normalizedURL(trimmed) == nil {
            throw ServerSettingsError.invalidURL
        }
        if let token {
            let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            try tokens.write(trimmedToken)
            cachedToken = trimmedToken
            hasToken = !trimmedToken.isEmpty
        }
        defaults.set(trimmed, forKey: Self.serverURLKey)
        serverURLString = trimmed
    }

    func config() throws -> ServerConfig {
        guard !serverURLString.isEmpty else { throw ServerSettingsError.notConfigured }
        guard let url = Self.normalizedURL(serverURLString) else { throw ServerSettingsError.invalidURL }
        return ServerConfig(serverURL: url, apiToken: cachedToken ?? "")
    }

    // Accepts a bare host, a base URL, or the full stream endpoint pasted
    // from the README, and returns the base URL.
    static func normalizedURL(_ string: String) -> URL? {
        var string = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !string.contains("://") { string = "https://" + string }
        guard var components = URLComponents(string: string),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil else { return nil }

        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        let endpoint = "/api/v1/tracks/stream"
        if path.hasSuffix(endpoint) { path.removeLast(endpoint.count) }
        components.path = path
        return components.url
    }
}
