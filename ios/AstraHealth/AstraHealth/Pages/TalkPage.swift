import SwiftData
import SwiftUI

/// Tell Astra what you had, out loud or typed. It adds, changes and deletes meals for you.
struct TalkPage: View {
    @Environment(\.dismiss) private var dismiss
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
                        if let problem = listener.problem { trouble { ListenerTrouble(problem: problem) } }
                        if let problem = talk.problem { trouble { Text(problem).font(.astra(size: 14)) } }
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
            .onBackdrop(keyboardDone: false)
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
        await listener.start(expecting: FoodWords.mine(eaten: eaten, foods: foods)) { said in
            Task { await send(said, aloud: true) }
        }
    }

    private func send(_ text: String, aloud: Bool = false) async {
        listener.cancel()
        let answer = await talk.say(text)
        if answer == nil { typed = text }   // ready to send again
        // Astra asked something back: listen for the answer, like in a conversation.
        if aloud, let answer, talk.asks || answer.hasSuffix("?") { await listen() }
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

    private func trouble(@ViewBuilder _ message: () -> some View) -> some View {
        GlassCard(cornerRadius: 24, padding: 14) { message() }
    }

    private var controls: some View {
        VStack(spacing: Theme.gap) {
            if talk.asks { answers }
            SpeakField(listener: listener, typed: $typed, isTyping: $isTyping, hint: "Or type it", isBusy: talk.isThinking,
                       listen: { Task { await listen() } }, send: { text in Task { await send(text) } })
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .animation(.smooth, value: talk.asks)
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
