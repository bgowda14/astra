import SwiftUI

/// A text field with a microphone beside it. Typing stops the microphone.
struct SpeakField: View {
    let listener: Listener
    @Binding var typed: String
    /// The page hides its own keyboard button while this is true, since it would cover Send.
    @FocusState.Binding var isTyping: Bool
    let hint: String
    let isBusy: Bool
    let listen: () -> Void
    /// Gets what was typed. What was said goes to whoever started the listener.
    let send: (String) -> Void

    var body: some View {
        HStack(spacing: 10) {
            TextField(listener.isListening ? "Listening" : hint, text: $typed, axis: .vertical)
                .lineLimit(1...4)
                .focused($isTyping)
                .submitLabel(.send)
                .onSubmit { sendTyped() }
                .font(.astra(size: 16))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 18).padding(.vertical, 14)
                .frame(minHeight: 56)
                .background(Theme.paper, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            if typed.isEmpty {
                circle(listener.isListening ? "arrow.up" : "mic.fill", label: listener.isListening ? "Send" : "Talk") {
                    if listener.isListening { listener.finish() } else { listen() }
                }
                .background {
                    Circle().fill(Theme.rose.opacity(0.35))
                        .scaleEffect(listener.isListening ? 1.1 + listener.level * 0.5 : 1)
                        .animation(.smooth(duration: 0.15), value: listener.level)
                }
            } else {
                circle("arrow.up", label: "Send") { sendTyped() }
            }
        }
        .disabled(isBusy)
        .onChange(of: typed) {
            if !typed.isEmpty { listener.cancel() }
            if isTyping, typed.hasSuffix("\n") { sendTyped() }   // the return key, where it isn't a submit
        }
    }

    private func sendTyped() {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        typed = ""
        isTyping = false
        if !text.isEmpty { send(text) }
    }

    private func circle(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(Theme.onSolid)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 56, height: 56)
                .background(Circle().fill(Theme.solid))
        }
        .buttonStyle(Squish())
        .accessibilityLabel(label)
    }
}

/// Says why the microphone isn't working, with a way to iPhone Settings if that is where to fix it.
struct ListenerTrouble: View {
    let problem: Listener.Problem
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(problem.rawValue).font(.astra(size: 14))
            if problem == .notAllowed, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("Open iPhone Settings") { openURL(url) }.font(.astra(size: 15, weight: .medium))
            }
        }
    }
}
