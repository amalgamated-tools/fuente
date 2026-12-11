//
//  SetupLinkTests.swift
//  FuenteTests
//
//  Covers parsing the fuente://setup link from `fuente setup-qr`, and
//  applying it through the view model.
//

import Foundation
import HealthKit
import Testing
@testable import Fuente

struct SetupLinkTests {

    private func parse(_ string: String) throws -> SetupLink {
        try SetupLink.parse(URL(string: string)!)
    }

    @Test func parsesLinkFromServer() throws {
        // Exactly what backend/cmd/server/setupqr.go produces.
        let link = try parse("fuente://setup?server=http%3A%2F%2F192.168.1.10%3A8080&token=0123456789abcdef0123456789abcdef")
        #expect(link.serverURLString == "http://192.168.1.10:8080")
        #expect(link.serverURL.absoluteString == "http://192.168.1.10:8080")
        #expect(link.token == "0123456789abcdef0123456789abcdef")
    }

    @Test func decodesFormEncodingLikeGo() throws {
        // Go's url.Values.Encode output for the token "tok+/= &x"; matches
        // TestSetupLinkRoundTrips in the backend.
        let link = try parse("fuente://setup?server=http%3A%2F%2F192.168.1.10%3A8080&token=tok%2B%2F%3D+%26x")
        #expect(link.token == "tok+/= &x")
    }

    @Test func ignoresParameterOrderAndCase() throws {
        let link = try parse("FUENTE://Setup?token=abc&server=https%3A%2F%2Ffuente.example.com&extra=1")
        #expect(link.serverURLString == "https://fuente.example.com")
        #expect(link.token == "abc")
    }

    @Test(arguments: [
        ("https://setup?server=x&token=y", SetupLinkError.notSetupLink),
        ("fuente://other?server=https%3A%2F%2Fa.example&token=y", .notSetupLink),
        ("fuente://setup/more?server=https%3A%2F%2Fa.example&token=y", .notSetupLink),
        ("fuente://setup?token=y", .missingServer),
        ("fuente://setup?server=%20&token=y", .missingServer),
        ("fuente://setup?server=https%3A%2F%2Fa.example", .missingToken),
        ("fuente://setup?server=https%3A%2F%2Fa.example&token=+", .missingToken),
        ("fuente://setup?server=https%3A%2F%2Fa.example&server=https%3A%2F%2Fb.example&token=y", .duplicateParameter("server")),
        ("fuente://setup?server=https%3A%2F%2Fa.example&token=y&token=z", .duplicateParameter("token")),
    ])
    func rejectsMalformedLinks(link: String, error: SetupLinkError) {
        #expect(throws: error) { try parse(link) }
    }

    @Test func appliesServerAddressRules() {
        // A link can't do what Settings wouldn't allow: plain HTTP is for
        // local addresses only.
        #expect(throws: ServerSettingsError.insecureURL) {
            try parse("fuente://setup?server=http%3A%2F%2F8.8.8.8%3A8080&token=y")
        }
        #expect(throws: ServerSettingsError.invalidURL) {
            try parse("fuente://setup?server=ftp%3A%2F%2Fa.example&token=y")
        }
    }
}

@MainActor
struct SetupLinkViewModelTests {

    private func makeViewModel(
        serverURL: String, anchors: InMemoryAnchorStore,
        ping: @escaping () async throws -> Void = {}
    ) throws -> ExportViewModel {
        let suite = "SetupLinkTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set("", forKey: "serverURL")
        let settings = ServerSettings(defaults: defaults, tokens: InMemoryTokenStore())
        try settings.save(serverURL: serverURL, token: "old-token")
        return ExportViewModel(healthKit: ScriptedHealthKit(), anchors: anchors,
                               destination: RecordingDestination(), settings: settings,
                               destinationSettings: DestinationSettings(defaults: isolatedDefaults()),
                               pingServer: ping)
    }

    private func link(_ server: String, token: String = "new-token") throws -> SetupLink {
        var c = URLComponents(string: "fuente://setup")!
        c.queryItems = [URLQueryItem(name: "server", value: server), URLQueryItem(name: "token", value: token)]
        return try SetupLink.parse(c.url!)
    }

    @Test func newServerSavesSettingsAndResetsAnchors() async throws {
        let anchors = InMemoryAnchorStore()
        try anchors.save(HKQueryAnchor(fromValue: 1), for: HKQuantityTypeIdentifier.heartRate.rawValue)
        let viewModel = try makeViewModel(serverURL: "http://10.0.0.2:8080", anchors: anchors)
        let link = try link("https://fuente.example.com")

        #expect(viewModel.serverReplaced(by: link) == "http://10.0.0.2:8080")
        try viewModel.applySetupLink(link)

        #expect(viewModel.settings.serverURLString == "https://fuente.example.com")
        #expect(try viewModel.settings.config().apiToken == "new-token")
        #expect(anchors.anchors.isEmpty)
        await viewModel.waitForConnectionCheck()
        #expect(viewModel.statusMessage == "✅ Connected to your server. Server changed. Next sync will send your full history.")
    }

    @Test func sameServerOnlyUpdatesToken() async throws {
        let anchors = InMemoryAnchorStore()
        try anchors.save(HKQueryAnchor(fromValue: 1), for: HKQuantityTypeIdentifier.heartRate.rawValue)
        let viewModel = try makeViewModel(serverURL: "http://10.0.0.2:8080", anchors: anchors)
        let link = try link("http://10.0.0.2:8080/")

        #expect(viewModel.serverReplaced(by: link) == nil)
        try viewModel.applySetupLink(link)

        #expect(try viewModel.settings.config().apiToken == "new-token")
        #expect(anchors.anchors.count == 1)
        await viewModel.waitForConnectionCheck()
        #expect(viewModel.statusMessage == "✅ Connected to your server.")
    }

    @Test func sameServerAfterAServerChangeSaysConnected() async throws {
        // Re-scanning the same server must not repeat "Server changed…".
        let viewModel = try makeViewModel(serverURL: "http://10.0.0.2:8080", anchors: InMemoryAnchorStore())
        try viewModel.applySetupLink(try link("https://fuente.example.com"))
        await viewModel.waitForConnectionCheck()
        #expect(viewModel.statusMessage == "✅ Connected to your server. Server changed. Next sync will send your full history.")

        try viewModel.applySetupLink(try link("https://fuente.example.com", token: "newer-token"))
        await viewModel.waitForConnectionCheck()

        #expect(viewModel.statusMessage == "✅ Connected to your server.")
        #expect(try viewModel.settings.config().apiToken == "newer-token")
    }

    @Test func connectReportsWhatTheCheckFound() async throws {
        let cases: [(Error, String)] = [
            (ExportClientError.unauthorized,
             "⚠️ Saved, but the server rejected the API token. Check the token in Settings."),
            (ExportClientError.serverRejected(statusCode: 404),
             "Saved. This server is too old to check the connection; update it if your first sync fails."),
            (URLError(.cannotConnectToHost),
             "⚠️ Saved, but the server didn't respond (\(URLError(.cannotConnectToHost).localizedDescription)). Fuente will try again when you sync."),
        ]
        for (error, expected) in cases {
            let viewModel = try makeViewModel(
                serverURL: "http://10.0.0.2:8080", anchors: InMemoryAnchorStore(), ping: { throw error })
            try viewModel.applySetupLink(try link("http://10.0.0.2:8080"))
            await viewModel.waitForConnectionCheck()
            #expect(viewModel.statusMessage == expected)
            // The settings are saved even when the check fails.
            #expect(try viewModel.settings.config().apiToken == "new-token")
        }
    }

    @Test func noCurrentServerIsNotAReplacement() throws {
        let viewModel = try makeViewModel(serverURL: "", anchors: InMemoryAnchorStore())
        #expect(viewModel.serverReplaced(by: try link("http://10.0.0.2:8080")) == nil)
    }

    @Test func refusesWhileSyncing() throws {
        let viewModel = try makeViewModel(serverURL: "http://10.0.0.2:8080", anchors: InMemoryAnchorStore())
        viewModel.isExporting = true

        #expect(throws: SetupLinkError.syncInProgress) {
            try viewModel.applySetupLink(try link("https://fuente.example.com"))
        }
        #expect(viewModel.settings.serverURLString == "http://10.0.0.2:8080")
    }
}
