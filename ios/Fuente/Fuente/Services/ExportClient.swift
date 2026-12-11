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
    case redirected(to: String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Unexpected non-HTTP response from server."
        case .unauthorized:
            return "The server rejected the API token. Check it in Settings."
        case .serverRejected(let statusCode):
            return "Server rejected payload with status: \(statusCode)"
        case .redirected(let location):
            return "The server redirected to \(location). Fuente doesn't follow redirects; if that's your server, enter its address in Settings."
        }
    }
}

extension ExportClientError {
    // Server errors that a resend may fix: the server or its database is
    // restarting, or a proxy in front of it timed out.
    var isTransient: Bool {
        if case .serverRejected(let statusCode) = self {
            return [500, 502, 503, 504].contains(statusCode)
        }
        return false
    }
}

// Whether an upload failure may succeed if sent again: a transient server
// error, or the connection dropping or timing out. Resending is safe because
// the server skips records it already stored.
func isTransientUploadError(_ error: Error) -> Bool {
    if let error = error as? ExportClientError {
        return error.isTransient
    }
    if let error = error as? URLError {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost,
             .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost:
            return true
        default:
            return false
        }
    }
    return false
}

// Refuses every redirect. The Fuente server never redirects this endpoint,
// and following a 307/308 would resend the health data and token to an
// address that never passed ServerSettings' checks, such as plain HTTP to a
// public IP (NSAllowsLocalNetworking lets IP-address loads through ATS).
final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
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

        let (responseData, response) = try await session.data(for: request, delegate: RejectRedirects())

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ExportClientError.invalidResponse
        }
        if (300...399).contains(httpResponse.statusCode) {
            let location = httpResponse.value(forHTTPHeaderField: "Location")
                .flatMap { URL(string: $0, relativeTo: config.streamEndpoint)?.absoluteString } ?? "another address"
            throw ExportClientError.redirected(to: location)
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
