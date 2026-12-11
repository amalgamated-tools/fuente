//
//  ServerSettingsTests.swift
//  FuenteTests
//
//  Covers the server address and token settings, and that ExportClient
//  sends the token and reports a rejected one.
//

import Foundation
import Testing
@testable import Fuente

final class InMemoryTokenStore: TokenStore {
    var token: String?
    func read() -> String? { token }
    func write(_ token: String?) throws {
        self.token = (token?.isEmpty ?? true) ? nil : token
    }
}

@MainActor
struct ServerSettingsTests {

    private func makeSettings(tokens: InMemoryTokenStore = InMemoryTokenStore()) -> ServerSettings {
        let suite = "ServerSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        // Start from a blank address, regardless of the Simulator default.
        defaults.set("", forKey: "serverURL")
        return ServerSettings(defaults: defaults, tokens: tokens)
    }

    @Test(arguments: [
        ("https://fuente.example.com", "https://fuente.example.com"),
        ("fuente.example.com", "https://fuente.example.com"),
        ("http://192.168.1.10:8080/", "http://192.168.1.10:8080"),
        ("http://192.168.1.10:8080/api/v1/tracks/stream", "http://192.168.1.10:8080"),
        ("http://192.168.1.10:8080/api/v1/tracks/stream/", "http://192.168.1.10:8080"),
        ("https://example.com//", "https://example.com"),
        ("https://example.com/fuente/", "https://example.com/fuente"),
        ("  https://fuente.example.com \n", "https://fuente.example.com"),
    ])
    func normalizesServerURL(input: String, expected: String) {
        #expect(ServerSettings.normalizedURL(input)?.absoluteString == expected)
    }

    @Test(arguments: ["ftp://example.com", "https://", "https://example.com?x=1", "http://"])
    func rejectsInvalidServerURL(input: String) {
        #expect(ServerSettings.normalizedURL(input) == nil)
    }

    @Test(arguments: [
        "http://127.0.0.1:8080", "http://localhost:8080", "http://10.0.0.2", "http://172.16.0.1",
        "http://172.31.255.255", "http://192.168.1.10:8080", "http://169.254.1.1",
        "http://100.64.0.1", "http://100.101.102.103", "http://nas:8080", "http://nas.local",
        "http://NAS.Local.", "http://[::1]:8080", "http://[fd12:3456::1]", "http://[fe80::1]",
        "http://[0:0:0:0:0:0:0:1]:8080", "http://[::0001]", "http://[fe80::1%25en0]",
        "http://2130706433", "http://0x7f000001", "http://10.1", "http://0300.0250.1.1",
        "http://%31%30.0.0.1", "http://n%61s", "http://1nas:8080", "http://1abc",
        "http://[::ffff:10.0.0.1]", "http://[::ffff:c0a8:10a]",
        "https://fuente.example.com", "https://8.8.8.8",
    ])
    func allowsHTTPSAnywhereAndHTTPOnLocalAddresses(input: String) throws {
        _ = try ServerSettings.validatedURL(input)
    }

    @Test(arguments: [
        "http://fuente.example.com", "http://8.8.8.8", "http://172.32.0.1", "http://100.128.0.1",
        "http://192.169.1.1", "http://[2001:db8::1]", "http://nas.ts.net", "http://localhost.example.com",
        "http://134744072", "http://0x08080808", "http://010.0.0.1", "http://0x8.0x8.0x8.0x8",
        "http://99999999999", "http://[::ffff:8.8.8.8]",
        "http://8%2e8%2e8%2e8", "http://8%2E8.8.8:8080", "http://example%2ecom",
        "http://0x1g", "http://[::ffff:8.8.4.4]",
    ])
    func rejectsHTTPToPublicAddresses(input: String) {
        #expect(throws: ServerSettingsError.insecureURL) { try ServerSettings.validatedURL(input) }
    }

    @Test func insecureAddressIsNotSaved() throws {
        let tokens = InMemoryTokenStore()
        let settings = makeSettings(tokens: tokens)
        try settings.save(serverURL: "https://fuente.example.com", token: "old-token")
        #expect(throws: ServerSettingsError.insecureURL) {
            try settings.save(serverURL: "http://fuente.example.com", token: "new-token")
        }
        #expect(settings.serverURLString == "https://fuente.example.com")
        #expect(tokens.read() == "old-token")
    }

    @Test func configRequiresAnAddress() {
        let settings = makeSettings()
        #expect(throws: ServerSettingsError.notConfigured) { try settings.config() }
    }

    @Test func savesAddressAndToken() throws {
        let tokens = InMemoryTokenStore()
        let settings = makeSettings(tokens: tokens)

        try settings.save(serverURL: "http://10.0.0.2:8080", token: " secret-token \n")

        let config = try settings.config()
        #expect(config.streamEndpoint.absoluteString == "http://10.0.0.2:8080/api/v1/tracks/stream")
        #expect(config.apiToken == "secret-token")
        #expect(tokens.token == "secret-token")
        #expect(settings.hasToken)
    }

    @Test func nilTokenKeepsTheSavedOneAndEmptyRemovesIt() throws {
        let tokens = InMemoryTokenStore()
        let settings = makeSettings(tokens: tokens)
        try settings.save(serverURL: "https://a.example", token: "secret-token")

        try settings.save(serverURL: "https://b.example", token: nil)
        #expect(try settings.config().apiToken == "secret-token")

        try settings.save(serverURL: "https://b.example", token: "")
        #expect(try settings.config().apiToken == "")
        #expect(tokens.token == nil)
        #expect(!settings.hasToken)
    }

    @Test func settingsFieldDecidesWhetherToKeepReplaceOrRemoveToken() {
        #expect(SettingsView.tokenToSave(input: "", removeToken: false) == nil)
        #expect(SettingsView.tokenToSave(input: "  \n", removeToken: false) == nil)
        #expect(SettingsView.tokenToSave(input: " new-token ", removeToken: false) == "new-token")
        #expect(SettingsView.tokenToSave(input: "", removeToken: true) == "")
        #expect(SettingsView.tokenToSave(input: "new-token", removeToken: true) == "new-token")
    }

    @Test func invalidAddressIsNotSaved() throws {
        let settings = makeSettings()
        try settings.save(serverURL: "https://good.example", token: nil)

        #expect(throws: ServerSettingsError.invalidURL) {
            try settings.save(serverURL: "ftp://bad.example", token: "new-token")
        }
        #expect(settings.serverURLString == "https://good.example")
        #expect(!settings.hasToken)
    }
}

// Answers every request with a fixed status and records what was sent.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var statusCode = 200
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastRequest = request
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.statusCode,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"inserted":0,"skipped":0,"deleted":0}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// Redirects the first request to plain HTTP on a public IP, and records
// every request that reaches it.
final class RedirectingURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    static let target = URL(string: "http://8.8.8.8/api/v1/tracks/stream")!

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        if request.url == Self.target {
            let ok = HTTPURLResponse(url: Self.target, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: ok, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"inserted":0,"skipped":0,"deleted":0}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let redirect = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil,
                                       headerFields: ["Location": Self.target.absoluteString])!
        var next = request
        next.url = Self.target
        client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
        // Reached when the redirect is refused: deliver the 307 itself.
        client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// Serialized because StubURLProtocol's state is shared.
@Suite(.serialized)
@MainActor
struct ExportClientTests {

    private func makeClient(token: String) -> ExportClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let config = ServerConfig(serverURL: URL(string: "http://10.0.0.2:8080")!, apiToken: token)
        return ExportClient(config: { config }, session: URLSession(configuration: configuration))
    }

    @Test func sendsBearerTokenToStreamEndpoint() async throws {
        StubURLProtocol.statusCode = 200
        _ = try await makeClient(token: "secret-token").upload(Data())

        let request = try #require(StubURLProtocol.lastRequest)
        #expect(request.url?.absoluteString == "http://10.0.0.2:8080/api/v1/tracks/stream")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token")
    }

    @Test func omitsAuthorizationWithoutToken() async throws {
        StubURLProtocol.statusCode = 200
        _ = try await makeClient(token: "").upload(Data())

        #expect(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func pingSendsTokenToPingEndpoint() async throws {
        StubURLProtocol.statusCode = 200
        try await makeClient(token: "secret-token").ping()

        let request = try #require(StubURLProtocol.lastRequest)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "http://10.0.0.2:8080/api/v1/ping")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token")
    }

    @Test func pingReportsRejectedTokenAndMissingEndpoint() async {
        StubURLProtocol.statusCode = 401
        await #expect(throws: ExportClientError.unauthorized) {
            try await makeClient(token: "wrong").ping()
        }
        StubURLProtocol.statusCode = 404
        await #expect(throws: ExportClientError.serverRejected(statusCode: 404)) {
            try await makeClient(token: "t").ping()
        }
    }

    @Test func reportsRejectedToken() async {
        StubURLProtocol.statusCode = 401
        await #expect(throws: ExportClientError.unauthorized) {
            try await makeClient(token: "wrong").upload(Data())
        }
    }

    @Test func refusesRedirects() async throws {
        RedirectingURLProtocol.requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectingURLProtocol.self]
        let config = ServerConfig(serverURL: URL(string: "http://10.0.0.2:8080")!, apiToken: "secret-token")
        let client = ExportClient(config: { config }, session: URLSession(configuration: configuration))

        await #expect(throws: ExportClientError.redirected(to: "http://8.8.8.8/api/v1/tracks/stream")) {
            try await client.upload(Data("health data".utf8))
        }
        // Nothing was sent to the redirect target.
        #expect(RedirectingURLProtocol.requests.map(\.url) == [URL(string: "http://10.0.0.2:8080/api/v1/tracks/stream")!])
    }

    @Test func missingConfigFailsBeforeAnyRequest() async {
        StubURLProtocol.lastRequest = nil
        let client = ExportClient(config: { throw ServerSettingsError.notConfigured })

        #expect(throws: ServerSettingsError.notConfigured) { try client.validateConfig() }
        await #expect(throws: ServerSettingsError.notConfigured) { try await client.upload(Data()) }
        #expect(StubURLProtocol.lastRequest == nil)
    }
}
