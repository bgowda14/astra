import Foundation
import Observation

/// Your private notes. They go only to your own server over Tailscale, never to
/// an AI company, and wait on this phone while home can't be reached.
@MainActor
@Observable
final class PrivateNotes {
    static let shared = PrivateNotes()

    /// The wall display is shared, so it has no notes. (The simulator counts as
    /// the display for volume, but shows notes so the page can be tried there.)
    static let available: Bool = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] != nil
        || !SystemVolume.isDisplayPhone

    static let longest = 4000

    /// A note, a remembered fact or a past conversation.
    struct Item: Identifiable, Equatable, Decodable {
        let kind: String
        let number: Int
        let at: String
        let text: String
        let reply: String

        var id: String { "\(kind)-\(number)" }
        var date: Date? { try? Date(at, strategy: .iso8601) }
        private enum CodingKeys: String, CodingKey {
            case kind, number = "id", at, text, reply
        }
    }

    /// Written here, not yet on the server.
    struct Pending: Identifiable, Equatable, Codable {
        let id: String
        let text: String
        let at: Date
    }

    private(set) var waiting: [Pending] = []
    private(set) var latest: [Item] = []
    /// Why the last attempt to reach home failed.
    private(set) var problem: String?
    /// Set by the "New Note" shortcut: open the Notes page, ready to type.
    var wantsNewNote = false

    /// The server's Tailscale *name*: it only resolves while Tailscale is on, so
    /// a note can't reach a stranger's device that happens to share the number.
    /// Override with launch arg `-AstraNotesURL http://host:port`.
    private let base: URL = UserDefaults.standard.string(forKey: "AstraNotesURL").flatMap(URL.init(string:))
        ?? URL(string: "http://\(AstraConfig.notesHost):8000")!
    /// Nothing private is cached on the phone's disk by the connection.
    private let session = URLSession(configuration: .ephemeral)
    private var sending: Task<Void, Never>?

    private static let unreachable = "Can't reach home. Check that Tailscale is on."

    private init() {
        if let data = try? Data(contentsOf: Self.outbox),
           let saved = try? JSONDecoder().decode([Pending].self, from: data) {
            waiting = saved
        }
    }

    /// Keeps a new note and returns its id (nil if there was nothing to keep).
    @discardableResult
    func add(_ text: String) -> String? {
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.longest))
        guard !text.isEmpty else { return nil }
        let note = Pending(id: UUID().uuidString, text: text, at: Date())
        waiting.append(note)
        keep()
        return note.id
    }

    func isWaiting(_ id: String) -> Bool { waiting.contains { $0.id == id } }

    /// Sends everything that is waiting, oldest first.
    func flush() async {
        if let sending { return await sending.value }
        let task = Task {
            while let note = waiting.first {
                let body = ["id": note.id, "text": note.text, "at": note.at.formatted(.iso8601)]
                guard await call("me/notes", method: "POST", body: body) != nil else { break }
                waiting.removeAll { $0.id == note.id }
                keep()
            }
            sending = nil
        }
        sending = task
        await task.value
    }

    /// Sends what is waiting, then fetches the latest notes.
    func refresh() async {
        await flush()
        guard let data = await call("me/notes"),
              let reply = try? JSONDecoder().decode(NotesReply.self, from: data) else { return }
        latest = reply.notes
    }

    /// Everything matching `query`, or nil if home couldn't be asked.
    func search(_ query: String) async -> [Item]? {
        guard let data = await call("me/search", method: "POST", body: ["query": query], patience: 20),
              let reply = try? JSONDecoder().decode(SearchReply.self, from: data) else { return nil }
        return reply.results
    }

    /// Deletes a note on the server. True once it's gone.
    func delete(_ item: Item) async -> Bool {
        guard item.kind == "note", await call("me/notes/\(item.number)", method: "DELETE") != nil else { return false }
        latest.removeAll { $0.id == item.id }
        return true
    }

    /// Throws away a note that never left the phone.
    func discard(_ note: Pending) {
        waiting.removeAll { $0.id == note.id }
        keep()
    }

    // MARK: -

    private struct NotesReply: Decodable { let notes: [Item] }
    private struct SearchReply: Decodable { let results: [Item] }
    private struct Failure: Decodable { let error: String }

    /// One request to astra-core. Returns the reply if it succeeded.
    private func call(_ path: String, method: String = "GET", body: [String: String]? = nil,
                      patience: TimeInterval = 8) async -> Data? {
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: patience)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(body)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                problem = (try? JSONDecoder().decode(Failure.self, from: data))?.error ?? Self.unreachable
                return nil
            }
            problem = nil
            return data
        } catch {
            if !Task.isCancelled { problem = Self.unreachable }
            return nil
        }
    }

    private static let outbox = URL.applicationSupportDirectory.appending(path: "notes-outbox.json")

    /// Saved even while the phone is locked (Siri), and left out of cloud backups.
    private func keep() {
        var file = Self.outbox
        do {
            try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(waiting)
                .write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
        } catch {
            problem = "This phone couldn't save the note."
        }
    }
}
