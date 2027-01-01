import SwiftData
import SwiftUI

/// Tell Astra what you had, out loud or typed. It adds, changes and deletes meals for you.
struct TalkPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \LibraryFood.name) private var foods: [LibraryFood]
    @Query(sort: \MealEntry.date, order: .reverse) private var eaten: [MealEntry]

    let talk: Talk
    @State private var listener = Listener()
    @State private var typed = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: Theme.gap) {
                        if talk.lines.isEmpty { examples }
                        ForEach(talk.lines) { Bubble(text: $0.text, isMine: $0.isMine) }
                        if listener.isListening, !listener.text.isEmpty {
                            Bubble(text: listener.text, isMine: true).opacity(0.6)
                        }
                        if talk.isThinking { thinking }
                        if let problem = listener.problem { trouble(problem.rawValue, opensSettings: problem == .notAllowed) }
                        if let problem = talk.problem { trouble(problem) }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(16)
                }
                .onChange(of: [talk.lines.count, listener.text.count, talk.isThinking ? 1 : 0, talk.asks ? 1 : 0]) {
                    withAnimation(.smooth) { scroll.scrollTo("end", anchor: .bottom) }
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .safeAreaInset(edge: .bottom) { controls }
            .onBackdrop()
            .navigationTitle("Talk to Astra")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(Theme.rose)
        .task { await listen() }
        .onDisappear { listener.cancel() }
        .onChange(of: scenePhase) { if scenePhase == .background { listener.cancel() } }
    }

    // MARK: Talking

    private func listen() async {
        guard !talk.isThinking else { return }
        await listener.start(expecting: expected) { said in
            Task { await send(said, aloud: true) }
        }
    }

    /// Your own foods and the latest ones in the diary.
    private var expected: [String] {
        var seen = Set<String>()
        return (eaten.prefix(40).map(\.name) + foods.map(\.name)).filter { seen.insert($0.lowercased()).inserted }
    }

    private func send(_ text: String, aloud: Bool = false) async {
        listener.cancel()
        let answer = await talk.say(text)
        if answer == nil { typed = text }   // ready to send again
        // Astra asked something back: listen for the answer, like in a conversation.
        if aloud, let answer, talk.asks || answer.hasSuffix("?") { await listen() }
    }

    private func sendTyped() {
        let text = typed
        typed = ""
        isTyping = false
        Task { await send(text) }
    }

    // MARK: Parts

    private var examples: some View {
        GlassCard(cornerRadius: 24, padding: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Just say what you had").font(.astra(size: 16, weight: .semibold))
                Text("“Two parathas and a chai”\n“Make that three”\n“Delete the samosa”\n“How much protein is left today?”")
                    .font(.astra(size: 15)).lineSpacing(4)
            }
        }
    }

    private var thinking: some View {
        HStack(spacing: 10) {
            ProgressView().tint(Theme.ink)
            Text("One moment").font(.astra(size: 15))
            Spacer()
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 6)
    }

    private var answers: some View {
        HStack(spacing: Theme.gap) {
            answer("Yes, delete", says: "yes", fill: Theme.solid, ink: Theme.onSolid)
            answer("No, keep", says: "no", fill: Theme.paper, ink: Theme.ink)
        }
    }

    private func answer(_ title: String, says: String, fill: Color, ink: Color) -> some View {
        Button { Task { await send(says) } } label: {
            Text(title)
                .font(.astra(size: 15, weight: .medium)).foregroundStyle(ink)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Capsule().fill(fill))
        }
        .buttonStyle(Squish())
    }

    private func trouble(_ message: String, opensSettings: Bool = false) -> some View {
        GlassCard(cornerRadius: 24, padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(message).font(.astra(size: 14))
                if opensSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("Open iPhone Settings") { openURL(url) }.font(.astra(size: 15, weight: .medium))
                }
            }
        }
    }

    private var controls: some View {
        VStack(spacing: Theme.gap) {
            if talk.asks { answers }
            input
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .animation(.smooth, value: talk.asks)
    }

    private var input: some View {
        HStack(spacing: 10) {
            TextField(listener.isListening ? "Listening" : "Or type it", text: $typed, axis: .vertical)
                .lineLimit(1...4)
                .focused($isTyping)
                .font(.astra(size: 16))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 18).padding(.vertical, 14)
                .frame(minHeight: 56)
                .background(Theme.paper, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            if typed.isEmpty {
                circle(listener.isListening ? "arrow.up" : "mic.fill", label: listener.isListening ? "Send" : "Talk") {
                    if listener.isListening { listener.finish() } else { Task { await listen() } }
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
        .disabled(talk.isThinking)
        .onChange(of: typed) { if !typed.isEmpty { listener.cancel() } }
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

private struct Bubble: View {
    let text: String
    let isMine: Bool

    var body: some View {
        Text(text)
            .font(.astra(size: 16))
            .foregroundStyle(isMine ? Theme.onSolid : Theme.ink)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(isMine ? Theme.solid : Theme.paper, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .frame(maxWidth: .infinity, alignment: isMine ? .trailing : .leading)
            .padding(isMine ? .leading : .trailing, 40)
            .accessibilityLabel(isMine ? "You said: \(text)" : "Astra: \(text)")
    }
}
