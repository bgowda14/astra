import ActivityKit
import AppIntents
import AVFAudio
import Speech
import UIKit

/// Talking to Astra from the Action button without opening the app: it listens,
/// does what you asked and answers aloud. A card at the top of the screen shows
/// it live and stays until you swipe it away; the Island shows that Astra is busy
/// (iOS wants a Live Activity up while an app records). How each step went is
/// reported to the home server (never the words).
@MainActor
final class IslandSession {
    static let shared = IslandSession()

    private(set) var isRunning = false
    /// What the card and the Island show right now.
    private(set) var state = IslandAttributes.ContentState(stage: .done, text: "")
    /// The app's own listening, paused while this has the mic.
    weak var appVoice: VoiceEngine?

    private var audio: IslandAudio?
    /// The app's pieces for talking to Astra, kept for a few minutes so that
    /// "turn them red" still knows you meant the lights after another press.
    private var pieces: (connection: ConnectionManager, brain: Brain, used: Date)?
    private var activity: String?   // the Live Activity's id
    private var steps: [String] = []
    private var stopRequested = false
    private var listenAgain = false
    private var cardsDrawn = 0
    private var shownAt = Date.distantPast
    private var trailing: Task<Void, Never>?

    /// The Action button. Returns once the mic is on, so the card can appear;
    /// the conversation carries on after. Pressed again, Astra stops talking and listens.
    func press() async {
        if isRunning {
            if state.stage != .listening { listenAgain = true }
            return
        }
        isRunning = true
        stopRequested = false
        listenAgain = false
        steps = []
        cardsDrawn = 0
        activity = nil
        appVoice?.suspend()

        let app = UIApplication.shared
        let place = switch app.applicationState {
        case .active: "app in front"
        case .inactive: "inactive"
        default: "background"
        }
        note("started: \(place), \(app.isProtectedDataAvailable ? "unlocked" : "locked")")
        state = .init(stage: .listening, text: "")
        do {
            activity = try Activity.request(attributes: IslandAttributes(),
                                            content: .init(state: state, staleDate: nil)).id
        } catch {
            note("island: failed (\(Self.describe(error)))")
        }

        var problem: String?
        if AVAudioApplication.shared.recordPermission != .granted
            || SFSpeechRecognizer.authorizationStatus() != .authorized {
            note("stopped: mic or speech permission missing")
            problem = "Open Astra once and allow the microphone."
        } else {
            do {
                let audio = IslandAudio()
                try audio.start()
                let began = Date()
                await NewEars.ready(within: 1)
                note("newer dictation: \(NewEars.state), \(Int(Date().timeIntervalSince(began) * 1000)) ms")
                try audio.listen()
                audio.chime()   // speak now
                self.audio = audio
            } catch {
                note("mic: failed (\(Self.describe(error)))")
                problem = "The mic didn't start. Press the button again."
            }
        }
        Task {
            if let problem {
                await show(.init(stage: .failed, text: problem), now: true)
            } else {
                await converse()
            }
            await close()
        }
    }

    /// The card's Stop button.
    func stop() { stopRequested = true }

    /// The card, drawn again each time it changes.
    func card() -> AstraCard {
        cardsDrawn += 1
        return AstraCard(state: state, running: isRunning)
    }

    // MARK: - The conversation

    private func converse() async {
        guard let audio else { return }
        let (connection, brain) = ready()   // connects while you speak
        defer {
            connection.disconnect()
            pieces?.used = Date()
        }

        // After each answer it listens again, until you say nothing more.
        var lastReply = ""
        for turn in 1...12 {
            guard let said = await listen(audio, after: lastReply) else { return }
            await show(.init(stage: .thinking, heard: said.text, text: "", level: 0.3), now: true)

            for _ in 0..<30 where !connection.isConnected { try? await Task.sleep(for: .milliseconds(200)) }
            guard connection.isConnected else {
                note("brain: not reachable")
                return await show(.init(stage: .failed, heard: said.text,
                                        text: "I can't reach home. Check that Tailscale is on."), now: true)
            }
            let asked = Date()
            switch brain.respond(to: said.text, voice: said.clip) {
            case .end:   // "stop", "never mind", "that's all"
                return await show(.init(stage: .done, heard: said.text, text: "Okay."), now: true)
            case .say(let text):
                lastReply = text
                await show(.init(stage: .speaking, heard: said.text, text: text, level: 0.7), now: true)
                await audio.sayLocally(text)
            case .stream(let events):
                lastReply = await answer(events, to: said.text, through: audio)
            }
            note("turn \(turn): answered in \(String(format: "%.1f", Date().timeIntervalSince(asked))) s, "
                 + "\(audio.clips) voice clips so far")
            if stopRequested { break }
            listenAgain = false
        }
        await show(.init(stage: .done, heard: state.heard, text: stopRequested ? "Stopped." : lastReply), now: true)
    }

    /// The connection and brain, wired as the app wires them. Fresh after five
    /// quiet minutes.
    private func ready() -> (ConnectionManager, Brain) {
        if let pieces, Date().timeIntervalSince(pieces.used) < 300 {
            pieces.connection.connect()
            return (pieces.connection, pieces.brain)
        }
        let lights = LightsStore()
        let connection = ConnectionManager()
        connection.brief = true
        lights.send = { [weak connection] macs, on, hue, saturation, brightness in
            connection?.setLights(macs, on: on, hue: hue, saturation: saturation, brightness: brightness)
        }
        connection.onLightsState = { lights.update(fromServer: $0, sync: $1) }
        let brain = Brain(lights: lights, connection: connection)
        pieces = (connection, brain, Date())
        connection.connect()
        return (connection, brain)
    }

    /// One thing you say, shown word by word. Nil if there was nothing.
    private func listen(_ audio: IslandAudio, after reply: String) async -> (text: String, clip: Data)? {
        if !audio.isListening {
            do {
                try audio.listen()
            } catch {
                note("mic: failed (\(Self.describe(error)))")
                await show(.init(stage: .failed, text: "The mic stopped. Press the button again."), now: true)
                return nil
            }
        }
        await show(.init(stage: .listening, heard: reply, text: ""), now: true)

        var started = Date()
        var heard = "", changed = Date()
        var loud = Date(), room = 1.0   // when there was last a voice, and how loud the room is without one
        while !stopRequested {
            try? await Task.sleep(for: .milliseconds(150))
            let now = audio.snapshot()
            let fresh = now.text != heard
            if fresh { heard = now.text; changed = Date() }
            room = min(room, now.level)
            if now.level > max(0.3, room + 0.2) { loud = Date() }
            let quiet = Date().timeIntervalSince(changed)
            let silent = Date().timeIntervalSince(loud)
            let waited = Date().timeIntervalSince(started)
            // A pause ends it: no new words and no voice. In a noisy room (music, the TV)
            // the sound never stops, so then no new words for longer is enough.
            let pause = Self.pause(after: heard)
            if !heard.isEmpty, quiet > pause, silent > 0.9 || quiet > max(pause, 2.6) {
                // Astra's own voice coming back through the mic isn't you.
                guard VoiceEngine.isEcho(heard, of: reply) else { break }
                _ = audio.hush()
                guard (try? audio.listen()) != nil else { break }
                heard = ""
                started = Date()
                loud = Date()
                continue
            }
            if heard.isEmpty, waited > (reply.isEmpty ? 8 : 7) { break }
            if waited > 27 { break }   // the mic keeps the last 30 s
            await show(.init(stage: .listening, heard: reply, text: heard, level: now.level), now: fresh)
        }
        let clip = audio.voiceClip(seconds: min(Date().timeIntervalSince(started), 27.5))
        let ears = audio.usedNewEars ? "newer" : "older"
        let problem = audio.hush()
        note("heard: \(heard.split(separator: " ").count) words (\(ears) dictation)\(problem.map { ", recognizer: \($0)" } ?? "")")
        if stopRequested {
            await show(.init(stage: .done, heard: reply, text: "Stopped."), now: true)
            return nil
        }
        if heard.isEmpty || VoiceEngine.isOnlyFiller(heard) {
            await show(.init(stage: reply.isEmpty ? .failed : .done,
                             text: reply.isEmpty ? "I didn't catch anything." : reply), now: true)
            return nil
        }
        return (heard, clip)
    }

    /// How long a pause means you're finished: short after a whole request, longer
    /// after an "um", a lone word, or one that needs something after it ("turn on the").
    private static func pause(after heard: String) -> TimeInterval {
        let words = heard.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard let last = words.last else { return 2.4 }
        if words.count == 1, ["stop", "yes", "yeah", "no", "okay", "thanks", "cancel"].contains(last) { return 1.2 }
        if words.count == 1 || VoiceEngine.isOnlyFiller(heard) || leadsOn.contains(last) { return 2.4 }
        return 1.2
    }

    private static let leadsOn: Set<String> = [
        "a", "an", "the", "and", "or", "but", "to", "of", "for", "with", "from", "at", "in", "by", "my", "your",
        "is", "are", "if", "that", "because", "so", "then", "um", "uh", "like", "about", "called", "named",
    ]

    /// Shows the brain's reply as it arrives and speaks it. Returns its text.
    private func answer(_ events: AsyncThrowingStream<BrainEvent, Error>, to question: String,
                        through audio: IslandAudio) async -> String {
        var reply = "", fallback: String?, question = question
        let clipsBefore = audio.clips
        func cut() -> Bool { stopRequested || listenAgain }
        do {
            for try await event in events {
                if cut() { break }
                switch event {
                case .heard(let better):
                    question = better
                case .text(let delta):
                    reply += delta
                case .audio(let wav):
                    audio.play(wav)
                case .done(let text, let chunks):
                    reply = text
                    if chunks == 0 { fallback = text }
                case .failed(let message, let chunks):
                    reply = message
                    if chunks == 0 { fallback = message }
                }
                await show(.init(stage: reply.isEmpty ? .thinking : .speaking, heard: question, text: reply,
                                 level: 0.7))
            }
        } catch {
            note("brain: stopped answering")
            reply = (error as? ConnectionManager.BrainError)?.spoken ?? "Sorry, something went wrong on my end."
            fallback = reply
        }
        await show(.init(stage: .speaking, heard: question, text: reply, level: 0.7), now: true)
        // If the card never appeared, open the Island once so the answer is seen.
        if cardsDrawn == 0 { await Self.update(activity, state, open: true) }
        // No voice from the server: use the phone's.
        if let fallback, audio.clips == clipsBefore, !cut() { await audio.sayLocally(fallback) }
        await audio.finishSpeaking(unless: cut)
        return reply.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Puts the mic and the Island away. The card stays until you swipe it.
    private func close() async {
        audio?.stop()
        audio = nil
        trailing?.cancel()
        note("card: drawn \(cardsDrawn) times")
        // Free for the next press at once; what follows only tidies up.
        let finished = (activity: activity, state: state, steps: steps)
        activity = nil
        isRunning = false
        refreshCard()   // without its Stop button
        appVoice?.resume()
        if let id = finished.activity { await Self.dismiss(id, finished.state) }
        await Self.report(finished.steps)
    }

    // MARK: - Showing it

    /// Updates the card and the Island: at once for something new, otherwise a
    /// few times a second.
    private func show(_ new: IslandAttributes.ContentState, now: Bool = false) async {
        var new = new
        // An update can carry only a little, and only a few lines are seen.
        if new.text.count > 420 { new.text = "…" + new.text.suffix(420) }
        if new.heard.count > 160 { new.heard = String(new.heard.prefix(160)) + "…" }
        state = new
        trailing?.cancel()
        if !now, Date().timeIntervalSince(shownAt) < 0.3 {
            trailing = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { await publish() }
            }
            return
        }
        await publish()
    }

    private func publish() async {
        shownAt = Date()
        refreshCard()
        await Self.update(activity, state)
    }

    private func refreshCard() { AstraCardIntent.reload() }

    /// Updates the Island. Only `open` makes iOS open it up (and it closes by itself).
    private nonisolated static func update(_ id: String?, _ state: IslandAttributes.ContentState,
                                           open: Bool = false) async {
        for activity in Activity<IslandAttributes>.activities where activity.id == id {
            let alert: AlertConfiguration? = open
                ? .init(title: "Astra", body: "\(state.text)", sound: .named("silence.wav"))
                : nil
            await activity.update(.init(state: state, staleDate: nil), alertConfiguration: alert)
        }
    }

    private nonisolated static func dismiss(_ id: String, _ state: IslandAttributes.ContentState) async {
        for activity in Activity<IslandAttributes>.activities where activity.id == id {
            await activity.end(.init(state: state, staleDate: nil), dismissalPolicy: .immediate)
        }
    }

    // MARK: - Report

    private func note(_ step: String) { steps.append(step) }

    private static func describe(_ error: Error) -> String {
        let e = error as NSError
        return "\(e.domain) \(e.code): \(e.localizedDescription)"
    }

    private static func report(_ steps: [String]) async {
        for host in AstraConfig.serverHosts {
            var request = URLRequest(url: URL(string: "http://\(host):8000/debug/island")!, timeoutInterval: 4)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(["steps": steps])
            if (try? await URLSession.shared.data(for: request)) != nil { return }
        }
    }
}

/// The mic, the recognizer and Astra's voice on one audio engine. It starts once,
/// with the button press, and stays on: iOS won't reliably let an app in the
/// background start the mic a second time.
@MainActor
private final class IslandAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    /// The app's own mic helper: it also keeps the clip that says who is speaking.
    private let tap = MicTap()
    private let heard = Heard()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let speaker = Speaker()
    private var task: SFSpeechRecognitionTask?
    private var analyzer: SpeechAnalyzer?
    private var analysis: Task<Void, Never>?
    private var ends = Date.distantPast
    private(set) var clips = 0

    var isListening: Bool { task != nil }

    private struct Unusable: Error {}

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .duckOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else { throw Unusable() }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        Self.wire(input, format: micFormat, tap: tap, heard: heard)
        engine.prepare()
        try engine.start()
    }

    /// Starts turning what comes in from now on into words.
    func listen() throws {
        guard let recognizer, recognizer.supportsOnDeviceRecognition, engine.isRunning else { throw Unusable() }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true   // the audio stays on the phone
        // Apple asks for no more than 100 of these; names in the home come first.
        request.contextualStrings = Array(SpeechWords.all.prefix(100))
        let turn = heard.clear()
        task = Self.recognize(recognizer, request, into: heard, turn: turn)
        tap.setRequest(request)
        startNewEars(turn: turn)
    }

    /// Apple's newer dictation, which hears better and knows every name in SpeechWords.
    /// The older one keeps running beside it, so a request is never lost if this one
    /// isn't ready or stops.
    private func startNewEars(turn: Int) {
        guard let (locale, format) = NewEars.found else { return }
        let dictation = VoiceEngine.makeDictation(locale)
        let analyzer = SpeechAnalyzer(modules: [dictation])
        let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.analyzer = analyzer
        tap.setAnalyzerInput(feed, format: format)
        let heard = heard
        analysis = Task {
            do {
                let context = AnalysisContext()
                context.contextualStrings[.general] = SpeechWords.all
                try await analyzer.setContext(context)
                try await analyzer.start(inputSequence: input)
                var finished = ""
                for try await result in dictation.results {
                    let text = VoiceEngine.join(finished, String(result.text.characters))
                    if result.isFinal { finished = text }
                    heard.set(better: text.trimmingCharacters(in: .whitespaces), turn: turn)
                }
            } catch {}   // the older one carries on
        }
    }

    /// Stops turning sound into words (the mic stays on). Returns what went
    /// wrong, if nothing at all was heard.
    func hush() -> String? {
        tap.setRequest(nil)
        task?.cancel()
        task = nil
        tap.setAnalyzerInput(nil, format: nil)
        analysis?.cancel()
        analysis = nil
        if let old = analyzer {
            analyzer = nil
            Task { await old.cancelAndFinishNow() }
        }
        return heard.problem
    }

    var usedNewEars: Bool { heard.usedBetter }

    func snapshot() -> (text: String, level: Double) { heard.snapshot }

    func voiceClip(seconds: Double) -> Data { tap.recentAudio(seconds: seconds) }

    /// A short rising note: "go ahead".
    func chime() {
        let frames = AVAudioFrameCount(format.sampleRate * 0.16)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = frames
        var phase = 0.0
        for i in 0..<Int(frames) {
            let along = Double(i) / Double(frames)
            phase += 2 * .pi * (along < 0.5 ? 660 : 990) / format.sampleRate
            samples[i] = Float(sin(phase) * sin(.pi * along) * 0.18)
        }
        schedule(buffer)
    }

    /// Queues one sentence of the reply.
    func play(_ wav: Data) {
        guard let buffer = VoiceEngine.decodeWAV(wav, format: format) else { return }
        schedule(buffer)
        clips += 1
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        guard engine.isRunning else { return }
        ends = max(ends, Date()).addingTimeInterval(Double(buffer.frameLength) / format.sampleRate)
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    /// The phone's own voice, when the server sends none.
    func sayLocally(_ text: String) async {
        speaker.speak(text)
        for _ in 0..<80 where speaker.isBusy { try? await Task.sleep(for: .milliseconds(250)) }
    }

    /// Waits until everything queued has been heard (or `cut` says stop).
    func finishSpeaking(unless cut: () -> Bool) async {
        while Date() < ends.addingTimeInterval(0.3), !cut() {
            try? await Task.sleep(for: .milliseconds(150))
        }
        if cut() {
            player.stop()
            speaker.stop()
        }
        ends = .distantPast
    }

    func stop() {
        _ = hush()
        speaker.stop()
        player.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // The mic and recognizer call back on other threads, so their callbacks are
    // made outside the main actor.

    private nonisolated static func wire(_ input: AVAudioInputNode, format: AVAudioFormat, tap: MicTap,
                                         heard: Heard) {
        tap.onLevel = { heard.set(level: Double($0)) }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in tap.process(buffer) }
    }

    private nonisolated static func recognize(_ recognizer: SFSpeechRecognizer,
                                              _ request: SFSpeechAudioBufferRecognitionRequest,
                                              into heard: Heard, turn: Int) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let problem = (error as NSError?).map { "\($0.domain) \($0.code)" }
            heard.set(text: result?.bestTranscription.formattedString, problem: problem, turn: turn)
        }
    }
}

/// Whether Apple's newer dictation can be used here. Looked up once, then remembered
/// while the app is in memory.
@MainActor
private enum NewEars {
    private(set) static var found: (locale: Locale, format: AVAudioFormat)?
    private(set) static var state = "not ready"
    private static var looking: Task<Void, Never>?

    /// Waits for the look-up, but not for long: the older recognizer can start without it.
    static func ready(within seconds: Double) async {
        if found == nil, looking == nil {
            looking = Task {
                await look()
                looking = nil
            }
        }
        let limit = Date().addingTimeInterval(seconds)
        while looking != nil, Date() < limit { try? await Task.sleep(for: .milliseconds(25)) }
    }

    private static func look() async {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            state = "not supported"
            return
        }
        let probe = VoiceEngine.makeDictation(locale)
        do {   // downloads Apple's English model the first time
            if let install = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                state = "downloading"
                try await install.downloadAndInstall()
            }
        } catch {
            state = "download failed"
            return
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe]) else {
            state = "no audio format"
            return
        }
        found = (locale, format)
        state = "ready"
    }
}

/// What the mic and recognizers have learned, kept behind a lock.
private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private var better = ""   // from the newer dictation
    private var level = 0.0
    private var failure: String?
    private var turn = 0

    /// Starts a new turn; late results of the one before are ignored.
    func clear() -> Int {
        lock.withLock {
            turn += 1
            text = ""
            better = ""
            failure = nil
            return turn
        }
    }

    func set(text new: String?, problem: String?, turn from: Int) {
        lock.withLock {
            guard from == turn else { return }
            if let new, !new.isEmpty { text = new }
            if let problem, failure == nil { failure = problem }
        }
    }

    func set(better new: String, turn from: Int) {
        lock.withLock { if from == turn, !new.isEmpty { better = new } }
    }

    func set(level new: Double) { lock.withLock { level = new } }

    var snapshot: (text: String, level: Double) { lock.withLock { (preferred ? better : text, level) } }
    var usedBetter: Bool { lock.withLock { preferred } }
    /// The newer one's words, unless it has fallen well behind the older one.
    private var preferred: Bool {
        !better.isEmpty && better.split(separator: " ").count * 2 >= text.split(separator: " ").count
    }
    var problem: String? { lock.withLock { text.isEmpty && better.isEmpty ? failure : nil } }
}
