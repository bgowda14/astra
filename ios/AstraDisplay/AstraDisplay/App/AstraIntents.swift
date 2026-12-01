import AppIntents
import Foundation
import Observation

/// What a shortcut has asked the open app to do.
@MainActor
@Observable
final class ShortcutRequests {
    static let shared = ShortcutRequests()
    /// Start listening, as if you had said "Hey Astra".
    var talk = false
}

/// For the Action button: opens Astra already listening.
struct TalkToAstraIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Astra"
    static let description = IntentDescription("Opens Astra and starts listening.")
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        ShortcutRequests.shared.talk = true
        return .result()
    }
}

/// For the Action button: talk to Astra without opening the app. A live card
/// shows it. (Audio-recording intents must keep a Live Activity up while they record.)
struct IslandAskIntent: AudioRecordingIntent, LiveActivityIntent {
    /// The name it was first installed under, so an Action button set to it keeps working.
    static let persistentIdentifier = "IslandTestIntent"
    static let title: LocalizedStringResource = "Ask Astra"
    static let description = IntentDescription("Talk to Astra without opening the app.")

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetIntent {
        await IslandSession.shared.press()
        return .result(snippetIntent: AstraCardIntent())
    }
}

/// Draws the live card; iOS asks again each time the conversation moves on.
struct AstraCardIntent: SnippetIntent {
    static let title: LocalizedStringResource = "Astra Card"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        .result(view: IslandSession.shared.card())
    }
}

/// The card's "Ask again" button: listens for another request, on the same card.
struct AskAgainIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Ask Again"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await IslandSession.shared.press()
        return .result()
    }
}

/// The card's Stop button.
struct StopAstraIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Astra"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        IslandSession.shared.stop()
        return .result()
    }
}

enum LightsState: String, AppEnum {
    case on, off

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Lights"
    static let caseDisplayRepresentations: [LightsState: DisplayRepresentation] = [.on: "on", .off: "off"]
}

/// "Hey Siri, Astra lights on": switches every light without opening the app.
struct LightsIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch the Lights"
    static let description = IntentDescription("Turns all of Astra's lights on or off.")

    @Parameter(title: "Lights", requestValueDialog: "On or off?")
    var state: LightsState

    static var parameterSummary: some ParameterSummary { Summary("Turn the lights \(\.$state)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Over Tailscale, or directly on the laptop's "Astra Home" Wi-Fi.
        for host in AstraConfig.serverHosts {
            var request = URLRequest(url: URL(string: "http://\(host):8000/lights")!, timeoutInterval: 6)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["on": state == .on])
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if reply["ok"] as? Bool == true { return .result(dialog: "Lights \(state.rawValue).") }
            let why = reply["error"] as? String ?? "The lights didn't respond."
            return .result(dialog: "\(why)")
        }
        return .result(dialog: "I can't reach Astra at home. Check that Tailscale is on.")
    }
}

/// "Hey Siri, note to Astra": saves a note without opening the app. It works
/// from the lock screen too (it can add notes, never read them).
struct SaveNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Save a Note"
    static let description = IntentDescription("Saves a private note on your Astra server.")

    @Parameter(title: "Note", requestValueDialog: "What should I save?")
    var text: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard PrivateNotes.available else {
            return .result(dialog: "Private notes only work on your own iPhone.")
        }
        guard let id = PrivateNotes.shared.add(text) else {
            return .result(dialog: "There was nothing to save.")
        }
        await PrivateNotes.shared.flush()
        if PrivateNotes.shared.isWaiting(id) {
            return .result(dialog: "Saved on your phone. Astra will send it home when it can.")
        }
        return .result(dialog: "Saved.")
    }
}

/// Opens Astra on the Notes page with the keyboard up.
struct NewNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "New Note"
    static let description = IntentDescription("Opens Astra, ready for a new private note.")
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        PrivateNotes.shared.wantsNewNote = PrivateNotes.available
        return .result()
    }
}

struct AstraShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TalkToAstraIntent(),
                    phrases: ["Talk to \(.applicationName)",
                              "Open \(.applicationName) and listen"],
                    shortTitle: "Talk to Astra", systemImageName: "waveform")
        AppShortcut(intent: IslandAskIntent(),
                    phrases: ["Ask \(.applicationName)",
                              "\(.applicationName) in the island"],
                    shortTitle: "Ask Astra", systemImageName: "waveform.circle")
        AppShortcut(intent: LightsIntent(),
                    phrases: ["\(.applicationName) lights \(\.$state)",
                              "Turn \(\.$state) the lights in \(.applicationName)",
                              "Turn the lights \(\.$state) in \(.applicationName)",
                              "\(.applicationName) lights"],
                    shortTitle: "Lights", systemImageName: "lightbulb.fill")
        AppShortcut(intent: SaveNoteIntent(),
                    phrases: ["Note to \(.applicationName)",
                              "Save a note in \(.applicationName)",
                              "Take a note in \(.applicationName)"],
                    shortTitle: "Save a Note", systemImageName: "square.and.pencil")
        AppShortcut(intent: NewNoteIntent(),
                    phrases: ["New note in \(.applicationName)"],
                    shortTitle: "New Note", systemImageName: "note.text.badge.plus")
    }
}
