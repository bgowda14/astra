import SwiftUI

/// Private notes and search: write something down, then find it again among your
/// notes, what Astra remembers and past conversations. Nothing here uses an AI company.
struct NotesPage: View {
    @Environment(AppState.self) private var appState
    private let notes = PrivateNotes.shared

    @State private var draft = ""
    @State private var query = ""
    /// nil until the current search has come back.
    @State private var results: [PrivateNotes.Item]?
    @State private var toDelete: Doomed?
    @State private var saved = 0
    @FocusState private var focus: Field?

    private enum Field { case draft, search }

    /// A note someone asked to delete, waiting for their yes.
    private struct Doomed {
        let text: String
        let delete: @MainActor () -> Void
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.gap) {
            composer.frame(width: 280)
            VStack(alignment: .leading, spacing: 10) {
                searchField
                SectionLabel(text: searching ? "Found" : "Latest notes", tint: Theme.ink.opacity(0.8))
                    .padding(.leading, 6)
                list
            }
        }
        .foregroundStyle(Theme.ink)
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, Theme.pageVertical)
        // A tap on empty space puts the keyboard away.
        .contentShape(Rectangle())
        .onTapGesture { focus = nil }
        .sensoryFeedback(.success, trigger: saved)
        // Notes are fetched only while this page is the one on screen.
        .task(id: appState.visiblePage == .notes) {
            guard appState.visiblePage == .notes else { focus = nil; return }
            await notes.refresh()
        }
        // Search as you type, after a short pause.
        .task(id: query) {
            results = nil
            guard searching else { return }
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            let found = await notes.search(query)
            if !Task.isCancelled { results = found }
        }
        .onChange(of: notes.wantsNewNote, initial: true) {
            guard notes.wantsNewNote else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(700))   // let the page arrive
                focus = .draft
                notes.wantsNewNote = false
            }
        }
        .onChange(of: focus != nil || !draft.isEmpty) { _, busy in appState.isWriting = busy }
        .confirmationDialog("Delete this note?", isPresented: Binding(get: { toDelete != nil },
                                                                     set: { if !$0 { toDelete = nil } }),
                            titleVisibility: .visible, presenting: toDelete) { note in
            Button("Delete", role: .destructive) { note.delete() }
        } message: { note in
            Text(note.text)
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The title makes room while you write, so Save stays above the keyboard.
            if focus != .draft {
                PageHeader(title: "Notes", subtitle: "Private · your server")
                    .transition(.opacity)
            }
            VStack(alignment: .trailing, spacing: 8) {
                TextField("Write a note…", text: $draft, axis: .vertical)
                    .lineLimit(2, reservesSpace: true)   // Save stays above the keyboard
                    .font(.astra(size: 16))
                    .focused($focus, equals: .draft)
                    .frame(maxWidth: .infinity, alignment: .leading)
                let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                DropletButton(title: "Save", symbol: "arrow.up", height: 36, action: save)
                    .disabled(empty)
                    .opacity(empty ? 0.35 : 1)
            }
            .padding(12)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            Text(status)
                .font(.astra(size: 12))
                .foregroundStyle(notes.problem == nil ? Theme.ink.opacity(0.7) : Theme.alarm)
                .lineLimit(3)
        }
        .padding(16)
        .panel(.paper, radius: 34)
        .animation(.smooth(duration: 0.3), value: focus)
    }

    private var status: String {
        let count = notes.waiting.count
        let held = count == 0 ? "" : " \(count) waiting on this phone."
        if let problem = notes.problem { return problem + held }
        return count == 0 ? "Kept on your server. Never sent to an AI company." : "Sending…" + held
    }

    private func save() {
        guard notes.add(draft) != nil else { return }
        draft = ""
        focus = nil
        saved += 1
        Task { await notes.refresh() }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink.opacity(0.7))
            TextField("Search notes and past chats", text: $query)
                .focused($focus, equals: .search)
                .submitLabel(.search)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                    focus = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.ink.opacity(0.7))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .font(.astra(size: 14))
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frosted(in: .capsule)
    }

    private var list: some View {
        PagerScrollView(page: .notes) {
            LazyVStack(alignment: .leading, spacing: 10) {
                if searching {
                    if let results {
                        if results.isEmpty { message("Nothing found", "Try other words") }
                        ForEach(results) { row($0) }
                    } else {
                        message(notes.problem == nil ? "Searching…" : "Search didn't work",
                                notes.problem ?? "Looking on your server")
                    }
                } else {
                    ForEach(notes.waiting.reversed()) { note in
                        NoteCard(symbol: "clock.arrow.circlepath", tint: Theme.ember, text: note.text,
                                 detail: "Waiting to send") {
                            toDelete = Doomed(text: note.text) { notes.discard(note) }
                        }
                    }
                    if notes.latest.isEmpty && notes.waiting.isEmpty {
                        message("No notes yet", "Write one, or say “Hey Siri, note to Astra”")
                    }
                    ForEach(notes.latest) { row($0) }
                }
            }
            .padding(.bottom, 20)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private func row(_ item: PrivateNotes.Item) -> some View {
        let (symbol, tint, source) = switch item.kind {
        case "note": ("note.text", Theme.rose, "Note")
        case "memory": ("brain", Theme.coral, "Astra remembers")
        default: ("bubble.left.and.bubble.right.fill", Theme.plum, "Conversation")
        }
        let when = item.date?.formatted(.dateTime.month().day().hour().minute()) ?? ""
        return NoteCard(symbol: symbol, tint: tint, text: item.text, reply: item.reply,
                        detail: "\(source) · \(when)",
                        onDelete: item.kind == "note" ? { toDelete = Doomed(text: item.text) { delete(item) } } : nil)
    }

    private func delete(_ item: PrivateNotes.Item) {
        Task {
            if await notes.delete(item) { results?.removeAll { $0.id == item.id } }
        }
    }

    private func message(_ title: String, _ detail: String) -> some View {
        GlassCard(cornerRadius: 24, padding: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.astra(size: 16, weight: .semibold))
                Text(detail).font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7))
            }
        }
    }
}

private struct NoteCard: View {
    let symbol: String
    let tint: Color
    let text: String
    var reply = ""
    let detail: String
    var onDelete: (() -> Void)?

    var body: some View {
        GlassCard(cornerRadius: 24, padding: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(tint.opacity(0.15)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(text).font(.astra(size: 14, weight: .semibold)).lineLimit(6)
                    if !reply.isEmpty {
                        Text(reply).font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.8)).lineLimit(4)
                    }
                    Text(detail).font(.astra(size: 11)).foregroundStyle(Theme.ink.opacity(0.7))
                }
                Spacer(minLength: 0)
                if let onDelete {
                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.ink.opacity(0.7))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete")
                }
            }
        }
    }
}
