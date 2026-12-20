import Foundation

struct SessionResponse: Decodable {
    let session_id: String
}

struct MessageResponse: Decodable {
    let response: String
}

struct ErrorResponse: Decodable {
    let error: String
}

/// A thin HTTP client for the assistant daemon.
///
/// The app is a pure UI: it knows nothing about Ollama, memory paths, MCP
/// servers, or subprocesses. It only talks to the daemon over HTTP. The
/// daemon (a long-running process) owns all of that.
@MainActor
final class AssistantBackend {
    private let session: URLSession
    private let baseURL: URL
    private let token: String?

    init() {
        let config = BackendConfig.load()
        baseURL = config.baseURL
        token = config.token

        let configuration = URLSessionConfiguration.default
        // Assistant responses can be slow (LLM + MCP tool calls); give them room.
        configuration.timeoutIntervalForRequest = 120
        session = URLSession(configuration: configuration)
    }

    // MARK: - Public API

    /// Poll `/health` until the daemon is reachable, or time out.
    func start() async throws {
        for _ in 0..<40 {
            do {
                _ = try await healthCheck()
                return
            } catch {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        throw BackendError.message(
            "The assistant server did not respond. Make sure it is running."
        )
    }

    func healthCheck() async throws {
        _ = try await performRequest(path: "/health", method: "GET")
    }

    func createSession() async throws -> String {
        let response: SessionResponse = try await request(
            path: "/sessions",
            method: "POST",
            body: Data("{}".utf8)
        )
        return response.session_id
    }

    func send(_ text: String, sessionID: String) async throws -> String {
        let response: MessageResponse = try await request(
            path: "/sessions/\(sessionID)/messages",
            method: "POST",
            body: try JSONEncoder().encode(UserMessageRequest(text: text))
        )
        return response.response
    }

    func deleteSession(_ sessionID: String) async throws {
        _ = try await performRequest(path: "/sessions/\(sessionID)", method: "DELETE")
    }

    // MARK: - Private

    private func performRequest(
        path: String,
        method: String,
        body: Data? = nil
    ) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if isConnectionError(error) {
                throw BackendError.connectionLost
            }
            throw BackendError.message(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw BackendError.message("The assistant server returned an invalid response.")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            if let error = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
                throw BackendError.message(error.error)
            }
            throw BackendError.message("The assistant server returned HTTP \(httpResponse.statusCode).")
        }
        return data
    }

    private func request<Response: Decodable>(
        path: String,
        method: String,
        body: Data? = nil
    ) async throws -> Response {
        let data = try await performRequest(path: path, method: method, body: body)
        return try JSONDecoder().decode(Response.self, from: data)
    }
    // MARK: - Connection detection

    private func isConnectionError(_ error: URLError) -> Bool {
        switch error.code {
        case .cannotConnectToHost, .networkConnectionLost,
             .notConnectedToInternet, .timedOut, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }
}

private struct UserMessageRequest: Encodable {
    let text: String
}

enum BackendError: LocalizedError {
    case message(String)
    case connectionLost

    var errorDescription: String? {
        switch self {
        case .message(let message):
            return message
        case .connectionLost:
            return "Lost connection to the assistant server."
        }
    }
}
