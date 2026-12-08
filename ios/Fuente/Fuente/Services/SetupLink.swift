//
//  SetupLink.swift
//  Fuente
//
//  Parses the fuente://setup link that `fuente setup-qr` puts in a QR code.
//  Any web page or app can open a fuente:// link, so the app never applies
//  one without the user confirming the server address first.
//

import Foundation

enum SetupLinkError: LocalizedError, Equatable {
    case notSetupLink
    case missingServer
    case missingToken
    case duplicateParameter(String)
    case syncInProgress

    var errorDescription: String? {
        switch self {
        case .notSetupLink:
            return "This isn't a Fuente setup link."
        case .missingServer:
            return "The setup link has no server address."
        case .missingToken:
            return "The setup link has no API token."
        case .duplicateParameter(let name):
            return "The setup link has more than one \(name)."
        case .syncInProgress:
            return "Wait for the current sync to finish before connecting to a server."
        }
    }
}

struct SetupLink: Identifiable, Equatable {
    // The address exactly as the server printed it; ServerSettings stores
    // this text, and it has already passed the same validation.
    let serverURLString: String
    let serverURL: URL
    let token: String

    var id: String { serverURLString + "\n" + token }

    static func parse(_ url: URL) throws -> SetupLink {
        guard url.scheme?.lowercased() == "fuente", url.host?.lowercased() == "setup",
              url.path.isEmpty || url.path == "/",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { throw SetupLinkError.notSetupLink }

        var values: [String: String] = [:]
        for item in components.percentEncodedQueryItems ?? [] {
            guard item.name == "server" || item.name == "token" else { continue }
            guard values[item.name] == nil else { throw SetupLinkError.duplicateParameter(item.name) }
            values[item.name] = formDecode(item.value ?? "")
        }

        let server = (values["server"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !server.isEmpty else { throw SetupLinkError.missingServer }
        let token = (values["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SetupLinkError.missingToken }

        // Same rules as typing the address in Settings, including HTTPS
        // for anything that isn't on the local network.
        let validated = try ServerSettings.validatedURL(server)
        return SetupLink(serverURLString: server, serverURL: validated, token: token)
    }

    // The server builds the query with Go's url.Values.Encode, which writes
    // a space as "+". URLComponents leaves "+" alone, so decode it here.
    private static func formDecode(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: "%20")
        return spaced.removingPercentEncoding ?? value
    }
}
