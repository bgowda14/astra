import Foundation
import Observation

struct ChatTurn: Identifiable, Equatable {
    enum Who { case you, astra }
    let id = UUID()
    let who: Who
    var text: String
    let at = Date()
}

/// Talking to Astra from the Mac: hold ⌥Space and speak (let go to send), or tap
/// it and speak (a pause sends), or type in the Command Center. Replies stream in,
/// are spoken in Astra's voice and kept in the conversation log.
@MainActor
@Observable
final class AstraSession {
    enum Stage: Equatable { case idle, listening, thinking, speaking, failed }

    private(set) var stage: Stage = .idle
    /// What you're saying (live) or last said.
    private(set) var heard = ""
    /// Astra's answer as it arrives.
    private(set) var reply = ""
    /// Mic or voice loudness, 0...1, for the animation.
    private(set) var level = 0.0
    private(set) var turns: [ChatTurn] = []
    /// The talk panel is showing.
    private(set) var panelVisible = false
    var speakReplies = UserDefaults.standard.object(forKey: "SpeakReplies") as? Bool ?? true {
        didSet { UserDefaults.standard.set(speakReplies, forKey: "SpeakReplies") }
    }

    let voice = MacVoice()
    private let connection: Connection
    private let rules: Brain

    private var pressedAt: Date?
    private var finishRequested = false
    private var conversation: Task<Void, Never>?
    private var hideTimer: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    private var cutRequested = false

    init(connection: Connection, lights: LightsStore) {
        self.connection = connection
        rules = Brain(lights: lights, connection: connection)
        connection.onReminder = { [weak self] text, wav in self?.reminder(text, wav) }
    }

    var isBusy: Bool { stage == .listening || stage == .thinking || stage == .speaking }

    // MARK: The shortcut

    /// ⌥Space went down: listen (cutting Astra off if she's talking).
    func keyDown() {
        guard pressedAt == nil else { return }   // held keys can repeat
        pressedAt = Date()
        if stage == .listening {
            finishRequested = true   // second tap while listening: send now
            return
        }
        interrupt()
        conversation = Task { await converse(handsFree: false) }
    }

    /// ⌥Space came up: a long hold sends now; a quick tap keeps listening until you pause.
    func keyUp() {
        guard let pressedAt else { return }
        self.pressedAt = nil
        if Date().timeIntervalSince(pressedAt) >= 0.35, stage == .listening { finishRequested = true }
    }

    /// The mic button in the Command Center: like a tap of the shortcut.
    func toggleListening() {
        if stage == .listening {
            finishRequested = true
        } else {
            interrupt()
            conversation = Task { await converse(handsFree: true) }
        }
    }

    /// Typed in the Command Center.
    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        interrupt()
        conversation = Task { _ = await answer(text, clip: Data(), spoken: false) }
    }

    func stop() {
        interrupt()
        stage = .idle
        scheduleHide(after: 1.5)
    }

    private func interrupt() {
        cutRequested = true
        conversation?.cancel()
        voice.stopListening()
        voice.cancelRecognition()
        voice.stopSpeaking()
        finishRequested = false
    }

    // MARK: A conversation

    private func converse(handsFree: Bool) async {
        cutRequested = false
        showPanel()
        if !MacVoice.hasPermission, !(await MacVoice.askPermission()) {
            fail("Astra needs the microphone and speech recognition. Allow them in System Settings → Privacy & Security.")
            return
        }
        var handsFree = handsFree
        for _ in 1...8 {   // follow-ups while Astra keeps asking questions
            guard let said = await listen(handsFree: handsFree), !Task.isCancelled else { return }
            let lastReply = await answer(said.text, clip: said.clip, spoken: true)
            guard !Task.isCancelled, !cutRequested, lastReply.hasSuffix("?") else { break }
            handsFree = true
        }
        if !Task.isCancelled { scheduleHide(after: 7) }
    }

    /// One thing you say. Nil if nothing was heard.
    private func listen(handsFree: Bool) async -> (text: String, clip: Data)? {
        stage = .listening
        heard = ""
        finishRequested = false
        hideTimer?.cancel()
        do {
            try voice.startListening(words: connection.words)
        } catch {
            fail("The microphone didn't start.")
            return nil
        }
        voice.chime()
        let started = Date()
        var text = "", changed = Date()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(90))
            let now = voice.snapshot()
            level = now.level
            if now.text != text { text = now.text; changed = Date(); heard = text }
            let quiet = Date().timeIntervalSince(changed)
            let waited = Date().timeIntervalSince(started)
            if finishRequested { break }
            let words = text.split(separator: " ").count
            if handsFree || pressedAt == nil {
                if !text.isEmpty, quiet > (words < 2 ? 2.4 : 1.5) { break }
                if text.isEmpty, waited > 7 { break }
            }
            if waited > 30 { break }
        }
        let clip = voice.clip(seconds: min(Date().timeIntervalSince(started), 8))
        voice.stopListening()
        // The recognizer finishes its last words after the mic stops.
        for _ in 0..<8 where !voice.snapshot().final {
            try? await Task.sleep(for: .milliseconds(80))
        }
        text = voice.snapshot().text
        voice.cancelRecognition()
        level = 0
        guard !Task.isCancelled else { return nil }
        if text.trimmingCharacters(in: .whitespaces).isEmpty {
            stage = .idle
            reply = "I didn't catch anything."
            scheduleHide(after: 2.5)
            return nil
        }
        heard = text
        return (text, clip)
    }

    /// Sends one request and plays the reply. Returns the reply's text.
    private func answer(_ text: String, clip: Data, spoken: Bool) async -> String {
        cutRequested = false
        heard = text
        reply = ""
        stage = .thinking
        turns.append(ChatTurn(who: .you, text: text))
        turns.append(ChatTurn(who: .astra, text: ""))
        let index = turns.count - 1
        let speak = spoken || speakReplies
        startMeter()
        defer { meterTask?.cancel(); level = 0 }

        var fallback: String?
        var played = 0
        switch rules.respond(to: text, voice: clip) {
        case .end:
            reply = "Okay."
        case .say(let local):
            reply = local
            fallback = local
        case .stream(let events):
            do {
                for try await event in events {
                    if Task.isCancelled || cutRequested { break }
                    switch event {
                    case .text(let delta):
                        reply += delta
                        stage = .speaking
                    case .audio(let wav):
                        if speak { voice.play(wav); played += 1 }
                        stage = .speaking
                    case .done(let full, let chunks):
                        if !full.isEmpty { reply = full }
                        if chunks == 0 { fallback = reply }
                    case .failed(let message, let chunks):
                        reply = message
                        if chunks == 0 { fallback = message }
                    }
                    turns[safe: index]?.text = reply
                }
            } catch {
                reply = (error as? Connection.BrainError)?.spoken ?? "Sorry, something went wrong on my end."
                fallback = reply
            }
        }
        turns[safe: index]?.text = reply
        if speak, played == 0, let fallback, !cutRequested { voice.sayLocally(fallback) }
        stage = .speaking
        await voice.finishSpeaking { Task.isCancelled || self.cutRequested }
        if stage != .listening { stage = .idle }
        return reply.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Astra's voice drives the animation while she talks.
    private func startMeter() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, self.stage == .speaking || self.stage == .thinking else { continue }
                self.level = self.voice.outputLevel
            }
        }
    }

    private func reminder(_ text: String, _ wav: Data?) {
        turns.append(ChatTurn(who: .astra, text: text))
        Notifier.post(title: "Astra reminder", body: text)
        guard !isBusy else { return }
        reply = text
        heard = ""
        stage = .speaking
        showPanel()
        if let wav { voice.play(wav) } else { voice.sayLocally(text) }
        Task {
            await voice.finishSpeaking { false }
            if stage == .speaking { stage = .idle }
            scheduleHide(after: 6)
        }
    }

    private func fail(_ message: String) {
        stage = .failed
        reply = message
        scheduleHide(after: 6)
    }

    // MARK: The talk panel

    var onPanel: ((Bool) -> Void)?

    private func showPanel() {
        hideTimer?.cancel()
        panelVisible = true
        onPanel?(true)
    }

    private func scheduleHide(after seconds: Double) {
        hideTimer?.cancel()
        hideTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, !self.isBusy else { return }
            self.panelVisible = false
            self.onPanel?(false)
            if self.stage == .failed { self.stage = .idle }
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        get { indices.contains(index) ? self[index] : nil }
        set { if let newValue, indices.contains(index) { self[index] = newValue } }
    }
}

extension AstraSession {
    /// A sample exchange for screenshots.
    func loadDemo() {
        turns = [
            ChatTurn(who: .you, text: "What's on my calendar tonight?"),
            ChatTurn(who: .astra, text: "Just two things, sir: a design review at eleven and the gym right after."),
            ChatTurn(who: .you, text: "Set the lights to movie mode and pause the TV."),
            ChatTurn(who: .astra, text: "Done. Lights are in movie mode and the TV is paused."),
        ]
        heard = "Set the lights to movie mode and pause the TV."
        reply = "Done. Lights are in movie mode and the TV is paused."
        stage = .speaking
        level = 0.55
    }
}
