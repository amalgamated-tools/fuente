//
//  ExportClient.swift
//  Fuente
//
//  Thin HTTP client that streams a serialized Protobuf payload to the Go
//  backend, using the address and API token from ServerSettings.
//

import Foundation

protocol ExportClientProtocol {
    func validateConfig() throws
    func upload(_ payload: Data) async throws -> String
}

extension ExportClientProtocol {
    func validateConfig() throws {}
}

enum ExportClientError: LocalizedError, Equatable {
    case invalidResponse
    case unauthorized
    case serverRejected(statusCode: Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Unexpected non-HTTP response from server."
        case .unauthorized:
            return "The server rejected the API token. Check it in Settings."
        case .serverRejected(let statusCode):
            return "Server rejected payload with status: \(statusCode)"
        }
    }
}

struct ExportClient: ExportClientProtocol {
    // Read on every upload so changes in Settings apply to the next batch.
    var config: () throws -> ServerConfig
    var session: URLSession = .shared

    func validateConfig() throws {
        _ = try config()
    }

    // POSTs the raw binary Protobuf stream and returns the server's reply body.
    func upload(_ payload: Data) async throws -> String {
        let config = try config()
        var request = URLRequest(url: config.streamEndpoint)
        request.httpMethod = "POST"
        // Inform the Go server it's receiving a raw binary protobuf stream
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        if !config.apiToken.isEmpty {
            request.setValue("Bearer \(config.apiToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = payload

        let (responseData, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ExportClientError.invalidResponse
        }
        if httpResponse.statusCode == 401 {
            throw ExportClientError.unauthorized
        }
        guard httpResponse.statusCode == 200 else {
            throw ExportClientError.serverRejected(statusCode: httpResponse.statusCode)
        }
        return String(data: responseData, encoding: .utf8) ?? "OK"
    }
}
