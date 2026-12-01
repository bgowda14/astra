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
        HStack(alignment: .top, spacing: 24) {
            composer.frame(width: 280)
            VStack(alignment: .leading, spacing: 10) {
                searchField.padding(.top, 36)
                SectionLabel(text: searching ? "Found" : "Latest notes",
                             symbol: searching ? "magnifyingglass" : "note.text")
                list
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, 24)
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
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: "Notes", subtitle: "Private · your server")
            GlassCard(cornerRadius: 24, padding: 14) {
                VStack(alignment: .trailing, spacing: 10) {
                    TextField("Write a note…", text: $draft, axis: .vertical)
                        .lineLimit(2, reservesSpace: true)   // Save stays above the keyboard
                        .font(.system(size: 15))
                        .focused($focus, equals: .draft)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Save", action: save)
                        .buttonStyle(.glassProminent)
                        .tint(Theme.blue)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Text(status)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(notes.problem == nil ? .white.opacity(0.5) : Theme.amber)
                .lineLimit(3)
        }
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
            Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
            TextField("Search notes and past chats", text: $query)
                .focused($focus, equals: .search)
                .submitLabel(.search)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                    focus = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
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
                        NoteCard(symbol: "clock.arrow.circlepath", tint: Theme.amber, text: note.text,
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
        case "note": ("note.text", Theme.cyan, "Note")
        case "memory": ("brain", Theme.magenta, "Astra remembers")
        default: ("bubble.left.and.bubble.right.fill", Theme.violet, "Conversation")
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
        GlassCard(cornerRadius: 22, padding: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 16, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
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
        GlassCard(cornerRadius: 22, padding: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(tint.opacity(0.15)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(text).font(.system(size: 14, weight: .semibold)).lineLimit(6)
                    if !reply.isEmpty {
                        Text(reply).font(.system(size: 13)).foregroundStyle(.white.opacity(0.7)).lineLimit(4)
                    }
                    Text(detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
                }
                Spacer(minLength: 0)
                if let onDelete {
                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.4))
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
