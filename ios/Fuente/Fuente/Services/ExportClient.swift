//
//  ExportClient.swift
//  Fuente
//
//  Thin HTTP client that streams a serialized Protobuf payload to the Go
//  backend. The endpoint is injectable so tests and different environments
//  don't depend on a hardcoded address.
//

import Foundation

protocol ExportClientProtocol {
    func upload(_ payload: Data) async throws -> String
}

enum ExportClientError: LocalizedError {
    case invalidResponse
    case serverRejected(statusCode: Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Unexpected non-HTTP response from server."
        case .serverRejected(let statusCode):
            return "Server rejected payload with status: \(statusCode)"
        }
    }
}

struct ExportClient: ExportClientProtocol {
    // The Simulator shares the Mac's network, so localhost reaches the
    // host directly. A physical device must use the Mac's LAN IP.
    static var defaultEndpoint: URL {
        #if targetEnvironment(simulator)
        let host = "127.0.0.1"
        #else
        let host = "192.168.1.251" // <-- Swap this with your actual ipconfig output!
        #endif
        guard let url = URL(string: "http://\(host):8080/api/v1/tracks/stream") else {
            fatalError("Invalid endpoint URL — check ExportClient.defaultEndpoint")
        }
        return url
    }

    var endpoint: URL = ExportClient.defaultEndpoint
    var session: URLSession = .shared

    // POSTs the raw binary Protobuf stream and returns the server's reply body.
    func upload(_ payload: Data) async throws -> String {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        // Inform the Go server it's receiving a raw binary protobuf stream
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload

        let (responseData, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ExportClientError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            throw ExportClientError.serverRejected(statusCode: httpResponse.statusCode)
        }
        return String(data: responseData, encoding: .utf8) ?? "OK"
    }
}
