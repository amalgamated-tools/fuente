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

    var pingEndpoint: URL {
        serverURL.appending(path: "api/v1/ping")
    }
}

enum ServerSettingsError: LocalizedError, Equatable {
    case notConfigured
    case invalidURL
    case insecureURL

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Set your server address in Settings."
        case .invalidURL:
            return "Enter a server address like https://fuente.example.com or http://192.168.1.10:8080."
        case .insecureURL:
            return "Use https:// for this server. Plain http:// is only allowed for addresses on your local network or Tailscale, because the API token would be sent unencrypted."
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
        if !trimmed.isEmpty { _ = try Self.validatedURL(trimmed) }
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
        return ServerConfig(serverURL: try Self.validatedURL(serverURLString), apiToken: cachedToken ?? "")
    }

    // normalizedURL, plus the rule that the token never crosses the
    // internet unencrypted: http:// only for local and Tailscale addresses.
    static func validatedURL(_ string: String) throws -> URL {
        guard let url = normalizedURL(string) else { throw ServerSettingsError.invalidURL }
        // Judge the decoded host: "8%2e8%2e8%2e8" is 8.8.8.8 once decoded.
        if url.scheme?.lowercased() == "http", !isLocalHost(url.host(percentEncoded: false) ?? "") {
            throw ServerSettingsError.insecureURL
        }
        return url
    }

    // Hosts that stay on the local network or a Tailscale tailnet: loopback,
    // private and link-local IPs, Tailscale's 100.64.0.0/10, .local names,
    // and single-label names (local DNS or MagicDNS). These match what
    // NSAllowsLocalNetworking lets through ATS.
    //
    // Numeric hosts are parsed the way the system resolver parses them
    // (inet_aton / inet_pton), so spellings like 134744072, 0x08080808 or
    // 010.0.0.1 are judged by the address they really mean.
    static func isLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }

        if host.contains(":") {
            // Drop an IPv6 zone ID ("%en0", or "%25en0" as it appears in URLs).
            if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }
            guard let bytes = ipv6Bytes(host) else { return false }
            if bytes == [UInt8](repeating: 0, count: 15) + [1] { return true }  // ::1
            // IPv4-mapped (::ffff:a.b.c.d): judge the IPv4 address inside.
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                return isLocalIPv4(bytes[12...].reduce(0) { $0 << 8 | UInt32($1) })
            }
            return (bytes[0] & 0xFE) == 0xFC                                    // fc00::/7
                || (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)              // fe80::/10
        }

        if let address = ipv4Address(host) { return isLocalIPv4(address) }

        // A number inet_aton still rejected (say, out of range) or a 0x
        // literal: don't let it pass as a single-label hostname. Names that
        // merely start with a digit, like "1nas", are ordinary hostnames.
        if host.allSatisfy(\.isNumber) || host.hasPrefix("0x") { return false }

        if host == "localhost" || host.hasSuffix(".local") { return true }
        return !host.contains(".")
    }

    static func isLocalIPv4(_ address: UInt32) -> Bool {
        switch (UInt8(address >> 24), UInt8((address >> 16) & 0xFF)) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true
        default: return false
        }
    }

    // The IPv4 address the resolver would use for `host`, in host byte order,
    // or nil when it isn't a numeric IPv4 address in any accepted spelling.
    static func ipv4Address(_ host: String) -> UInt32? {
        var address = in_addr()
        guard inet_aton(host, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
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
