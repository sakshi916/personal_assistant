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
    }

    func newChat() async {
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
        messages.append(ChatMessage(role: .user, text: trimmed))
        isThinking = true
        defer { isThinking = false }
        do {
            let answer = try await backend.send(trimmed, sessionID: sessionID)
            messages.append(ChatMessage(role: .assistant, text: answer))
            return answer
        } catch {
            if case BackendError.connectionLost = error {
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
                try? await Task.sleep(for: .seconds(5))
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
