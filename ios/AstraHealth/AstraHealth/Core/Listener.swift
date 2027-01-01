import AVFoundation
import Speech

/// Turns what you say into text. Recognition runs on the phone itself wherever iOS can do that.
/// It stops by itself when you pause, and then hands over what it heard.
@MainActor @Observable
final class Listener {
    enum Problem: String {
        case notAllowed = "Turn on Microphone and Speech Recognition for ASTRA Health in iPhone Settings. You can still type."
        case unavailable = "The microphone isn't available right now. You can still type."
    }

    private(set) var isListening = false
    private(set) var text = ""
    /// How loud it is, 0 to 1.
    private(set) var level = 0.0
    private(set) var problem: Problem?

    /// Long enough to think of the next food.
    private static let pause = Duration.seconds(2.2)
    private static let silence = Duration.seconds(8)
    private static let lastWords = Duration.seconds(1.5)

    @ObservationIgnored private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var feed: AudioFeed?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var onDone: (String) -> Void = { _ in }
    @ObservationIgnored private var isFinishing = false
    /// Goes up whenever listening starts or stops, so late results are ignored.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var kept = ""
    @ObservationIgnored private var latest = ""
    @ObservationIgnored private var changedAt = Date.now

    /// `words` are names it should expect, such as My Foods.
    func start(expecting words: [String], onDone: @escaping (String) -> Void) async {
        guard !isListening else { return }
        turn += 1
        let mine = turn
        (problem, text, kept, latest, level) = (nil, "", "", "", 0)
        guard await Self.isAllowed() else { problem = .notAllowed; return }
        guard mine == turn else { return }   // closed while iOS was asking
        guard let recognizer, recognizer.isAvailable else { problem = .unavailable; return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = Array((words.prefix(30) + FoodWords.common).prefix(100))
        let feed = AudioFeed(request) { [weak self] loudness in
            Task { @MainActor in self?.hear(loudness, in: mine) }
        }
        self.feed = feed
        do { try openMicrophone(into: feed) } catch {
            tearDown()
            problem = .unavailable
            return
        }
        self.onDone = onDone
        isListening = true
        task = Self.recognize(request, with: recognizer) { [weak self] text, isOver in
            Task { @MainActor in self?.receive(text, isOver: isOver, in: mine) }
        }
        finish(after: Self.silence)
    }

    /// Closes the microphone, waits a moment for the last words, and hands over what was heard.
    func finish() {
        guard isListening, !isFinishing else { return }
        isFinishing = true
        closeMicrophone()
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: Self.lastWords)
            if !Task.isCancelled { self?.deliver() }
        }
    }

    private func deliver() {
        guard isListening else { return }
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        tearDown()
        if !said.isEmpty { onDone(said) }
    }

    /// Stops and forgets what was heard.
    func cancel() {
        tearDown()
        text = ""
    }

    private func tearDown() {
        turn += 1
        (isListening, isFinishing) = (false, false)
        timer?.cancel()
        closeMicrophone()
        task?.cancel()
        task = nil
    }

    private func closeMicrophone() {
        guard let feed else { return }
        self.feed = nil
        level = 0
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        feed.end()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func finish(after wait: Duration) {
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { self?.finish() }
        }
    }

    private func hear(_ loudness: Double, in turn: Int) {
        if turn == self.turn { level = level * 0.6 + loudness * 0.4 }
    }

    private func receive(_ new: String?, isOver: Bool, in turn: Int) {
        guard turn == self.turn else { return }
        if let new, !new.isEmpty, new != latest {
            if Self.startedOver(new, after: latest, gap: Date.now.timeIntervalSince(changedAt), isLast: isFinishing) { kept = text }
            latest = new
            text = kept.isEmpty ? new : "\(kept) \(new)"
            changedAt = .now
            if !isFinishing { finish(after: Self.pause) }
        }
        if isOver { deliver() }
    }

    /// After a pause, recognition on the phone may begin its text again from nothing. Then what
    /// came before has to be kept. A text about as long with the same words is only a correction.
    nonisolated static func startedOver(_ new: String, after old: String, gap: TimeInterval, isLast: Bool = false) -> Bool {
        let before = old.lowercased().split(separator: " "), now = new.lowercased().split(separator: " ")
        guard gap > 0.7, let first = before.first, now.first != first else { return false }
        if now.count * 2 <= before.count { return true }
        return !isLast && now.count <= before.count && now.filter(before.contains).count * 2 < now.count
    }

    // MARK: iOS

    private func openMicrophone(into feed: AudioFeed) throws {
        #if DEBUG
        // Lets the simulator "speak" a recording while testing.
        if let path = ProcessInfo.processInfo.environment["ASTRA_HEALTH_SPEECH"] {
            return try feed.play(AVAudioFile(forReading: URL(fileURLWithPath: path)))
        }
        #endif
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: .duckOthers)
        try session.setActive(true)
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw CocoaError(.featureUnsupported) }
        Self.tap(engine.inputNode, format: format, into: feed)
        engine.prepare()
        try engine.start()
    }

    // These are outside the main actor because iOS calls back on its own threads.

    nonisolated private static func tap(_ node: AVAudioInputNode, format: AVAudioFormat, into feed: AudioFeed) {
        node.removeTap(onBus: 0)
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in feed.take(buffer) }
    }

    nonisolated private static func recognize(_ request: SFSpeechAudioBufferRecognitionRequest, with recognizer: SFSpeechRecognizer,
                                              _ report: @escaping @Sendable (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            report(result?.bestTranscription.formattedString, result?.isFinal == true || error != nil)
        }
    }

    nonisolated private static func isAllowed() async -> Bool {
        #if DEBUG
        let needsMicrophone = ProcessInfo.processInfo.environment["ASTRA_HEALTH_SPEECH"] == nil
        #else
        let needsMicrophone = true
        #endif
        if needsMicrophone { guard await AVAudioApplication.requestRecordPermission() else { return false } }
        return await withCheckedContinuation { answer in
            SFSpeechRecognizer.requestAuthorization { answer.resume(returning: $0 == .authorized) }
        }
    }
}

/// Names that speech recognition wouldn't expect in an English sentence.
enum FoodWords {
    /// The latest foods in the diary, then My Foods.
    static func mine(eaten: [MealEntry], foods: [LibraryFood]) -> [String] {
        var seen = Set<String>()
        return (eaten.prefix(40).map(\.name) + foods.map(\.name)).filter { seen.insert($0.lowercased()).inserted }
    }

    static let common = [
        "paratha", "parathas", "aloo paratha", "roti", "rotis", "chapati", "chapatis", "naan", "poori", "pooris",
        "idli", "idlis", "dosa", "dosas", "masala dosa", "vada", "vadas", "uttapam", "upma", "pongal", "poha",
        "appam", "idiyappam", "puttu", "sambar", "rasam", "chutney", "kootu", "poriyal", "bisi bele bath",
        "ragi mudde", "ragi ball", "akki roti", "chitranna", "puliyogare", "curd rice", "lemon rice", "biryani",
        "chicken biryani", "pulao", "dal", "dal makhani", "rajma", "chole", "chana", "paneer", "palak paneer",
        "butter chicken", "chicken tikka", "tandoori chicken", "keema", "samosa", "samosas", "pakora", "pakoras",
        "bhaji", "pav bhaji", "vada pav", "kebab", "khichdi", "raita", "lassi", "buttermilk", "chai", "filter coffee",
        "ladoo", "jalebi", "gulab jamun", "payasam", "halwa", "mysore pak", "whey", "protein shake", "boiled eggs",
    ]
}

/// Carries sound from the audio thread to the recognizer. The request accepts sound from any thread.
private final class AudioFeed: @unchecked Sendable {
    private let request: SFSpeechAudioBufferRecognitionRequest
    private let onLevel: @Sendable (Double) -> Void

    init(_ request: SFSpeechAudioBufferRecognitionRequest, onLevel: @escaping @Sendable (Double) -> Void) {
        self.request = request
        self.onLevel = onLevel
    }

    func take(_ buffer: AVAudioPCMBuffer) {
        request.append(buffer)
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let sum = (0..<Int(buffer.frameLength)).reduce(Float(0)) { $0 + samples[$1] * samples[$1] }
        let decibels = 20 * log10(max(sqrt(sum / Float(buffer.frameLength)), 0.00001))
        onLevel(Double(min(max((decibels + 50) / 40, 0), 1)))
    }

    func end() { request.endAudio() }

    #if DEBUG
    func play(_ file: AVAudioFile) {
        Task.detached {
            while let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
                  (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 {
                self.take(buffer)
                try? await Task.sleep(for: .seconds(Double(buffer.frameLength) / file.processingFormat.sampleRate))
            }
        }
    }
    #endif
}
