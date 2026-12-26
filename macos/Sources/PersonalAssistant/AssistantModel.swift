import Combine
import Foundation

struct ChatMessage: Identifiable {
    enum Role {
        case user
        case assistant
    }

    let id = UUID()
    let role: Role
    let text: String
}

enum ConnectionState {
    case connecting
    case connected
    case disconnected
}

@MainActor
final class AssistantModel: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var status = "Connecting…"
    @Published private(set) var connectionState: ConnectionState = .connecting
    @Published private(set) var isThinking = false
    @Published var errorMessage: String?

    var isReady: Bool { connectionState == .connected }

    private let backend = AssistantBackend()
    private var sessionID: String?
    private var pendingJobID: String?
    private var healthMonitorTask: Task<Void, Never>?

    func start() async {
        connectionState = .connecting
        status = "Connecting…"
        do {
            try await backend.start()
            try await createSession()
            connectionState = .connected
            status = "Ready"
            errorMessage = nil
            startHealthMonitor()
        } catch {
            connectionState = .disconnected
            status = "Disconnected"
            errorMessage = error.localizedDescription
        }
    }

    func reconnect() async {
        await start()
        // If a job was in-flight when the connection dropped, resume polling it.
        if let jobID = pendingJobID {
            await resumeJob(jobID)
        }
    }

    func newChat() async {
        pendingJobID = nil
        if connectionState == .disconnected {
            await reconnect()
            return
        }
        messages = []
        status = "Starting a new chat…"
        do {
            try await createSession()
            status = "Ready"
        } catch {
            if case BackendError.connectionLost = error {
                connectionState = .disconnected
                status = "Disconnected"
                stopHealthMonitor()
            }
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func send(_ text: String) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let sessionID else { return nil }

        // If a previous job is still pending (e.g. after a reconnect), resume
        // polling it instead of submitting a duplicate.
        if let jobID = pendingJobID {
            return await resumeJob(jobID)
        }

        messages.append(ChatMessage(role: .user, text: trimmed))
        isThinking = true
        defer { isThinking = false }

        do {
            let jobID = try await backend.submitJob(trimmed, sessionID: sessionID)
            pendingJobID = jobID
            let answer = try await backend.pollJob(jobID)
            pendingJobID = nil
            messages.append(ChatMessage(role: .assistant, text: answer))
            return answer
        } catch {
            if case BackendError.connectionLost = error {
                // Keep pendingJobID so reconnect() can resume polling.
                connectionState = .disconnected
                status = "Disconnected"
                stopHealthMonitor()
            }
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Resume polling a job that was in-flight when the connection dropped.
    private func resumeJob(_ jobID: String) async -> String? {
        isThinking = true
        defer { isThinking = false }
        do {
            let answer = try await backend.pollJob(jobID)
            pendingJobID = nil
            messages.append(ChatMessage(role: .assistant, text: answer))
            return answer
        } catch {
            if case BackendError.connectionLost = error {
                // Still disconnected — keep the job ID for the next retry.
                connectionState = .disconnected
                status = "Disconnected"
                stopHealthMonitor()
            }
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func createSession() async throws {
        sessionID = try await backend.createSession()
    }

    // MARK: - Health Monitor

    private func startHealthMonitor() {
        healthMonitorTask?.cancel()
        healthMonitorTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if Task.isCancelled { break }
                do {
                    _ = try await backend.healthCheck()
                } catch {
                    connectionState = .disconnected
                    status = "Disconnected"
                    healthMonitorTask = nil
                    return
                }
            }
        }
    }

    private func stopHealthMonitor() {
        healthMonitorTask?.cancel()
        healthMonitorTask = nil
    }
}
