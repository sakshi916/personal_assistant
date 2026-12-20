import AppKit
import SwiftUI

// MARK: - Submit-aware NSTextView subclass

/// Subclasses NSTextView to intercept Enter / Shift+Enter / Tab
/// so the key handling lives *inside* the first responder.
private final class SubmitTextView: NSTextView {
    var onSubmit: (String) -> Void = { _ in }
    var onTab: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: // Return, keypad Enter
            if event.modifierFlags.contains(.shift) {
                // Shift+Enter → insert a newline (default behaviour)
                super.keyDown(with: event)
            } else {
                // Plain Enter → submit
                onSubmit(string)
            }
        case 48: // Tab
            onTab()
        default:
            super.keyDown(with: event)
        }
    }
}

// MARK: - Padded Text Editor (NSTextView with internal padding, font & cursor control)

private final class PaddedTextEditorCoordinator: NSObject, NSTextViewDelegate {
    @Binding var text: String

    init(text: Binding<String>) {
        _text = text
    }

    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        text = textView.string
    }
}

private struct PaddedTextEditor: NSViewRepresentable {
    @Binding var text: String
    var font: NSFont = .systemFont(ofSize: 14)
    var inset: CGFloat = 10
    var onSubmit: (String) -> Void = { _ in }
    var onTab: () -> Void = {}

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = SubmitTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = font
        textView.textContainerInset = NSSize(width: inset, height: inset)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        textView.insertionPointColor = .labelColor
        textView.onSubmit = onSubmit
        textView.onTab = onTab

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? SubmitTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        textView.font = font
        textView.textContainerInset = NSSize(width: inset, height: inset)
        textView.onSubmit = onSubmit
        textView.onTab = onTab
    }

    func makeCoordinator() -> PaddedTextEditorCoordinator {
        PaddedTextEditorCoordinator(text: $text)
    }
}

// MARK: - App Entry Point

@main
struct PersonalAssistantApp: App {
    @StateObject private var model = AssistantModel()

    var body: some Scene {
        WindowGroup("Assistant", id: "chat") {
            ChatWindow(model: model)
                .task { await model.start() }
        }
        .defaultSize(width: 520, height: 680)
        .windowResizability(.contentSize)

        MenuBarExtra("Assistant", systemImage: "waveform") {
            VoicePopup(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Chat Window

struct ChatWindow: View {
    @ObservedObject var model: AssistantModel
    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if model.messages.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "sparkles")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text("How can I help?")
                                    .font(.headline)
                                Text("Ask a question or use the voice popup in the menu bar.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                        }
                        ForEach(model.messages) { message in
                            messageView(message)
                                .id(message.id)
                        }
                        if model.isThinking {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Thinking…")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.leading, 8)
                            .id("thinking")
                        }
                    }
                    .padding(18)
                }
                .onChange(of: model.messages.count) { _ in
                    if let last = model.messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                .onChange(of: model.isThinking) { thinking in
                    if thinking { withAnimation { proxy.scrollTo("thinking", anchor: .bottom) } }
                }
            }
            Divider()
            if model.connectionState == .disconnected {
                disconnectedBanner
            } else {
                composer
            }
        }
        .frame(minWidth: 420, minHeight: 520)
        .alert("Assistant", isPresented: errorPresented) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Personal Assistant")
                    .font(.headline)
                Text(model.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await model.newChat() }
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .help("New chat")
            .disabled(!model.isReady)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var disconnectedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Disconnected")
                    .font(.caption.weight(.semibold))
                Text("The assistant server is not reachable.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Reconnect") {
                Task { await model.reconnect() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(14)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Message your assistant…")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 14))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                }
                PaddedTextEditor(
                    text: $draft,
                    font: .systemFont(ofSize: 14),
                    inset: 10,
                    onSubmit: send,
                    onTab: { draft += "    " }
                )
                .frame(minHeight: 44, maxHeight: 150)
                .background(Color.primary.opacity(0.06),
                           in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                )
            }
            Button {
                send(draft)
            } label: {
                Image(systemName: "arrow.up")
                    .font(.headline)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Circle())
            .disabled(!model.isReady || model.isThinking || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(14)
    }

    private func messageView(_ message: ChatMessage) -> some View {
        HStack {
            if message.role == .user { Spacer(minLength: 35) }
            VStack(alignment: .leading, spacing: 5) {
                Text(message.role == .user ? "You" : "Assistant")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if message.role == .user {
                    Text(message.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    MarkdownMessage(markdown: message.text)
                }
            }
            .padding(12)
            .background(
                message.role == .user ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.035),
                in: RoundedRectangle(cornerRadius: 12)
            )
            if message.role == .assistant { Spacer(minLength: 20) }
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )
    }

    private func send(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, model.isReady, !model.isThinking else { return }
        draft = ""
        Task { await model.send(text) }
    }
}
