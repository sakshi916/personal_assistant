import Foundation

struct SessionResponse: Decodable {
    let session_id: String
}

struct JobAcceptedResponse: Decodable {
    let job_id: String
}

struct JobStatusResponse: Decodable {
    let status: String
    let result: String?
    let error: String?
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
        // Individual requests are fast (job submit + poll). The long work
        // happens server-side in a background thread.
        configuration.timeoutIntervalForRequest = 30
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

    /// Submit a message as a background job. Returns the job ID immediately.
    func submitJob(_ text: String, sessionID: String) async throws -> String {
        let accepted: JobAcceptedResponse = try await request(
            path: "/sessions/\(sessionID)/messages",
            method: "POST",
            body: try JSONEncoder().encode(UserMessageRequest(text: text))
        )
        return accepted.job_id
    }

    /// Poll a job until it finishes. Throws on terminal error or connection loss.
    func pollJob(_ jobID: String) async throws -> String {
        while true {
            let status: JobStatusResponse = try await request(
                path: "/jobs/\(jobID)",
                method: "GET"
            )
            switch status.status {
            case "done":
                return status.result ?? ""
            case "error":
                throw BackendError.message(status.error ?? "Unknown error")
            default:
                try await Task.sleep(for: .seconds(10))
            }
        }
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

        // Retry transient connection errors up to 3 times before giving up.
        // The daemon may briefly drop a keep-alive socket between requests.
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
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
            } catch let error as URLError where isConnectionError(error) && attempt < maxAttempts {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            } catch let error as URLError where isConnectionError(error) {
                throw BackendError.connectionLost
            } catch {
                throw error
            }
        }
        throw BackendError.connectionLost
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
