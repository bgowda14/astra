import AudioToolbox
import AVFoundation
import Speech
import UIKit
import SwiftUI

struct ChatLine: Identifiable, Equatable {
    let id = UUID()
    let fromAstra: Bool
    var text: String
}

/// Astra's ears and mouth.
///
/// The mic runs continuously (with the iPhone's echo cancellation) into
/// Apple's on-device speech recognizer. While armed it only looks for the wake
/// word ("Astra", "Hey Astra"). After the wake word it captures the command
/// until you pause (endOfSpeechSilence), then hands the words and a few seconds of your
/// voice (so the server knows who's speaking) to `handler`. Replies play in
/// Astra's own voice, made on the home server; if the server can't be
/// reached, the phone's built-in voice takes over. Astra keeps listening while
/// it talks, so you can cut in. After answering it waits for "Astra" again,
/// unless the answer was a question (then it listens a few seconds for yours).
@MainActor
@Observable
final class VoiceEngine {
    enum Phase: Equatable { case off, armed, listening, thinking, speaking }
    enum Permission: Equatable { case unknown, granted, denied, unavailable }

    private(set) var phase: Phase = .off
    private(set) var permission: Permission = .unknown
    /// Smoothed mic level 0…1, drives the orb.
    private(set) var level: Double = 0
    /// What you're saying right now (partial transcript of the command).
    private(set) var liveText = ""
    private(set) var history: [ChatLine] = []
    /// Bumps each time a conversation starts / ends, so views can react.
    private(set) var conversationStarts = 0
    private(set) var conversationEnds = 0
    /// The iPhone's echo cancellation is on, so Astra can hear you while talking.
    private(set) var canBeInterrupted = false

    /// Decides what to do with a command and a clip of the speaker's voice.
    var handler: (@MainActor (String, Data) -> AssistantReply)?

    // Tuning
    /// How long you can pause before Astra decides you've finished.
    private let endOfSpeechSilence: TimeInterval = 2.0
    /// ...and if your last word sounds unfinished ("um", "and", "the").
    private let midThoughtSilence: TimeInterval = 4.0
    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "er", "erm", "hmm", "mm", "like", "so",
                                               "and", "but", "or", "because", "the", "a", "an", "to", "of",
                                               "with", "for", "my", "is", "was", "if", "then", "well", "you know"]
    /// Once a conversation starts, Astra keeps listening (no wake word needed)
    /// for 5 minutes after the last thing said. End it sooner with "that's
    /// all", "stop", "never mind", or a tap on the orb.
    /// How long Astra keeps listening with nobody talking. After an answer it
    /// goes back to waiting for "Astra", unless the answer was a question.
    private let wakeTimeout: TimeInterval = 8        // "Astra…" and then nothing
    private let questionTimeout: TimeInterval = 8    // she asked you something
    private let tapTimeout: TimeInterval = 10        // you tapped the orb
    private var listenLimit: TimeInterval = 8
    private let taskRecycle: TimeInterval = 50
    /// Audio captured before the wake word was recognised (it takes a moment).
    private let wakeLeadIn: TimeInterval = 2.5
    private let maxVoiceClip: TimeInterval = 8

    private let audio = AVAudioEngine()
    private let mic = MicTap()
    private let speaker = Speaker()
    private let player = AVAudioPlayerNode()
    private let clipFormat = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    // Apple's newer on-device recognizer (SpeechAnalyzer, iOS 26). Much more
    // accurate than SFSpeechRecognizer; used whenever the device supports it.
    // Its dictation model is preferred: it listens for the words in SpeechWords
    // (Tamil and Kannada song names), which the plain transcriber ignores.
    private(set) var usingNewRecognizer = false
    private var analyzerLocale: Locale?
    private var analyzerFormat: AVAudioFormat?
    private var analyzer: SpeechAnalyzer?
    private var analyzerTask: Task<Void, Never>?
    private var usesDictation = false
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var taskStarted = Date()
    private var listenStarted = Date()
    private var lastHeard = Date()
    /// In follow-up mode the whole transcript is the command (no wake word).
    private var followUp = false
    private var monitor: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// The reply currently streaming in from the brain.
    private var replyTask: Task<Void, Never>?
    /// All of the reply has arrived (so when the voice goes quiet, we're done).
    private var replyComplete = true
    /// What Astra is saying now, to tell your voice apart from its echo.
    private var replyText = ""
    private var clipsPending = 0
    private var clipGeneration = 0
    /// Astra's last reply and when it stopped talking: echo of it right after
    /// isn't you speaking.
    private var lastReply = ""
    private var stoppedTalkingAt = Date.distantPast

    private var isTalking: Bool { clipsPending > 0 || speaker.isBusy }

    // MARK: - Lifecycle

    /// The Action button / "Talk to Astra": listen as if you had said her name.
    func listenNow() {
        switch phase {
        case .off:
            listenAskedAt = Date()   // still starting up: listen as soon as the mic is ready
            Task { await start() }
        case .armed, .speaking, .thinking:
            tapOrb()
        case .listening:
            break
        }
    }

    private var listenAskedAt: Date?
    private var isStarting = false
    /// The app isn't on screen, so the mic stays off until it comes back.
    private var suspended = false

    /// Leaving the app: stop listening and let go of the mic.
    func suspend() {
        suspended = true
        guard phase != .off else { return }
        shutDown()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        Task { await start() }
    }

    func start() async {
        // Woken in the background by a shortcut, or the Action button has the mic.
        guard UIApplication.shared.applicationState != .background, !IslandSession.shared.isRunning else {
            suspended = true
            return
        }
        suspended = false
        #if DEBUG
        if let clip = UserDefaults.standard.string(forKey: "AstraSpeechClip") { return await rehearse(clip) }
        #endif
        guard phase == .off, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        guard await Self.requestSpeechPermission(),
              await AVAudioApplication.requestRecordPermission() else {
            permission = .denied
            return
        }
        usingNewRecognizer = await prepareNewRecognizer()
        guard usingNewRecognizer || (recognizer?.isAvailable ?? false) else {
            permission = .unavailable
            return
        }
        permission = .granted
        guard !suspended else { return }   // left the app while this was starting
        do {
            try configureSession()
            try startAudio()
        } catch {
            permission = .unavailable
            return
        }
        observeInterruptions()
        speaker.onIdle = { [weak self] in
            Task { @MainActor in self?.voiceWentQuiet() }
        }
        startRecognition()
        phase = .armed
        startMonitor()
        if let asked = listenAskedAt, Date().timeIntervalSince(asked) < 15 { tapOrb() }
        listenAskedAt = nil
    }

    private func restart() {
        guard !suspended else { return }
        shutDown()
        Task { await start() }
    }

    private func shutDown() {
        monitor?.cancel()
        stopRecognition()
        stopPlayback()
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        speaker.stop()
        phase = .off
    }

    /// Reminders waiting for Astra to finish what it's saying (or hearing).
    private var announcements: [(String, Data?)] = []

    /// Says a reminder out loud: brings up the orb, speaks, then listens for
    /// a reply ("thanks", "remind me again in ten minutes"). If Astra is busy
    /// talking or you're mid-sentence, it waits its turn.
    func announce(_ text: String, wav: Data?) {
        guard phase != .off else { return }
        if phase == .thinking || phase == .speaking || (phase == .listening && !liveText.isEmpty) {
            announcements.append((text, wav))
            return
        }
        if phase == .armed { conversationStarts += 1 }
        stopRecognition()
        AudioServicesPlaySystemSound(1007)   // soft notification tone
        append(ChatLine(fromAstra: true, text: text))
        replyText = text
        replyComplete = true
        if let wav, Self.decodeWAV(wav, format: clipFormat) != nil {
            playClip(wav)
        } else {
            sayLocally(text)
        }
    }

    /// Tap the orb: talk without the wake word, or interrupt Astra.
    func tapOrb() {
        switch phase {
        case .armed:
            startRecognition()
            beginListening(followUp: true, limit: tapTimeout)
        case .speaking, .thinking:
            stopReply()
            startRecognition()
            beginListening(followUp: true, limit: tapTimeout)
        case .listening:
            if liveText.isEmpty { endConversation() } else { finishCommand() }
        case .off:
            Task { await start() }
        }
    }

    // MARK: - Audio

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
    }

    private func startAudio() throws {
        let input = audio.inputNode
        // Echo cancellation: lets Astra hear you over its own voice. Not every
        // device (or the simulator) supports it; without it, Astra simply
        // doesn't listen while it talks.
        #if targetEnvironment(simulator)
        canBeInterrupted = false   // the simulator's echo cancellation just churns the audio setup
        #else
        canBeInterrupted = (try? input.setVoiceProcessingEnabled(true)) != nil
        #endif
        var format = input.outputFormat(forBus: 0)
        if canBeInterrupted && (format.channelCount == 0 || format.sampleRate == 0) {
            try? input.setVoiceProcessingEnabled(false)
            canBeInterrupted = false
            format = input.outputFormat(forBus: 0)
        }
        if canBeInterrupted {
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw NSError(domain: "Astra", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone"])
        }
        mic.onLevel = { [weak self] value in
            Task { @MainActor in self?.updateLevel(value) }
        }
        mic.onBurst = { [weak self] burst in
            Task { @MainActor in self?.heard(burst) }
        }
        input.removeTap(onBus: 0)
        Self.installTap(on: input, format: format, mic: mic)

        if player.engine == nil {
            audio.attach(player)
            audio.connect(player, to: audio.mainMixerNode, format: clipFormat)
        }
        audio.prepare()
        try audio.start()
    }

    /// Built outside the main actor: the tap block runs on the audio thread.
    nonisolated private static func installTap(on node: AVAudioInputNode, format: AVAudioFormat, mic: MicTap) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            mic.process(buffer)
        }
    }

    private func updateLevel(_ value: Float) {
        level = level * 0.6 + Double(value) * 0.4
        watchForYourVoice(Double(value))
    }

    /// Claps count whenever Astra isn't talking or in the middle of hearing a command.
    private var clapsAllowed: Bool {
        phase == .armed || (phase == .listening && liveText.isEmpty)
    }

    private func heard(_ burst: MicTap.Burst) {
        claps.hear(burst, enabled: clapsAllowed)
    }

    /// Double clap -> turn the lights on (when Astra isn't talking or hearing a command).
    let claps = ClapDetector()

    // MARK: - Stopping the moment you talk

    /// Mic loudness (0…1) that counts as someone speaking. Echo cancellation
    /// keeps Astra's own voice well below this.
    private static let voiceThreshold = 0.42
    /// How long it must stay that loud: long enough to ignore a cough or a clink.
    private static let voiceHold: TimeInterval = 0.18
    /// If no actual words follow a pause, Astra carries on after this long.
    private static let falseAlarmResume: TimeInterval = 1.2
    private var loudSince: Date?
    private var pausedForYou: Date?

    /// While Astra talks: pause playback the instant your voice comes in,
    /// before the recognizer has even worked out the words.
    private func watchForYourVoice(_ value: Double) {
        guard phase == .speaking, canBeInterrupted, clipsPending > 0, pausedForYou == nil else {
            loudSince = nil
            return
        }
        if value >= Self.voiceThreshold {
            let since = loudSince ?? Date()
            loudSince = since
            if Date().timeIntervalSince(since) >= Self.voiceHold {
                player.pause()
                pausedForYou = Date()
            }
        } else {
            loudSince = nil
        }
    }

    /// Words heard that Astra wasn't saying itself.
    static func newWords(_ heard: String, notIn reply: String) -> Int {
        let replyWords = Set(reply.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init))
        return heard.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
            .filter { !replyWords.contains($0) }.count
    }

    private func observeInterruptions() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw == AVAudioSession.InterruptionType.ended.rawValue else { return }
            Task { @MainActor in self?.restart() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.restart() }
        })
        // The audio hardware reconfigured (echo cancellation switching on,
        // AirPods connecting, ...). The engine stops itself; start it again.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.recoverEngine() }
        })
    }

    private var lastRecovery = Date.distantPast

    /// Starts the audio engine again after it stopped. Called when the
    /// hardware reconfigures, and by the watchdog in `tick()` whenever the mic
    /// goes silent, so Astra never stays deaf.
    private func recoverEngine() {
        guard phase != .off, Date().timeIntervalSince(lastRecovery) > 1 else { return }
        lastRecovery = Date()
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return }
        audio.stop()
        input.removeTap(onBus: 0)
        Self.installTap(on: input, format: format, mic: mic)
        audio.prepare()
        do {
            try audio.start()
        } catch {
            return   // the watchdog tries again shortly
        }
        mic.markAlive()
        // The recognizer was fed nothing while the engine was down; start fresh.
        if phase == .armed || phase == .listening { startRecognition() }
        // Sentences queued on the old engine were dropped; play them again
        // rather than skipping words.
        if !unplayed.isEmpty {
            rescheduleUnplayed()
        }
    }

    // MARK: - Playing Astra's voice

    /// Clips scheduled but not yet fully played, oldest first. Kept so they
    /// can be scheduled again if the audio engine has to restart mid-reply.
    private var unplayed: [AVAudioPCMBuffer] = []

    /// Queues one spoken chunk (WAV from the server) to play after the others.
    private func playClip(_ wav: Data) {
        guard let buffer = Self.decodeWAV(wav, format: clipFormat) else { return }
        unplayed.append(buffer)
        schedule(buffer)
        startSpeaking()
    }

    /// How loud each queued clip is, step by step, and when it starts on the
    /// player's own clock: the ball moves to the words as they come out.
    private struct Loudness {
        let start: Double
        let steps: [Float]
    }
    private static let loudnessStep = 1.0 / 50
    @ObservationIgnored private var loudness: [Loudness] = []

    /// How loud Astra's own voice is at this moment, 0...1.
    var speechLevel: Double {
        guard phase == .speaking else { return 0 }
        if speaker.isBusy {
            // The phone's own voice doesn't tell; a speech-like rhythm stands in.
            let t = Date().timeIntervalSinceReferenceDate
            return max(0, 0.45 + 0.35 * sin(t * 13) * sin(t * 4.1) + 0.2 * sin(t * 7.3))
        }
        guard let now = playerSeconds,
              let clip = loudness.last(where: { $0.start <= now }) else { return 0 }
        let i = Int((now - clip.start) / Self.loudnessStep)
        return i < clip.steps.count ? Double(clip.steps[i]) : 0
    }

    private var playerSeconds: Double? {
        guard player.isPlaying, let node = player.lastRenderTime, node.isSampleTimeValid,
              let time = player.playerTime(forNodeTime: node), time.sampleRate > 0 else { return nil }
        return max(0, Double(time.sampleTime) / time.sampleRate)
    }

    private func noteLoudness(of buffer: AVAudioPCMBuffer) {
        let now = playerSeconds ?? 0
        // Follows on from the clip before it, if that one is still to be heard.
        let end = clipsPending > 1 ? loudness.last.map { $0.start + Double($0.steps.count) * Self.loudnessStep } ?? 0 : 0
        loudness.append(Loudness(start: max(now, end), steps: Self.loudness(of: buffer, step: Self.loudnessStep)))
        if loudness.count > 40 { loudness.removeFirst() }
    }

    /// Loudness in short steps. Speech sits around 0.02...0.25 RMS; this
    /// stretches that over 0...1 so quiet words still show.
    nonisolated static func loudness(of buffer: AVAudioPCMBuffer, step: Double) -> [Float] {
        guard let samples = buffer.floatChannelData?[0] else { return [] }
        let count = Int(buffer.frameLength), size = max(1, Int(buffer.format.sampleRate * step))
        return stride(from: 0, to: count, by: size).map { from in
            let to = min(from + size, count)
            var sum: Float = 0
            for i in from..<to { sum += samples[i] * samples[i] }
            return min(1, pow((sum / Float(to - from)).squareRoot() / 0.36, 0.8))
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        clipsPending += 1
        noteLoudness(of: buffer)
        let gen = clipGeneration
        Self.schedule(buffer, on: player) { [weak self] in
            Task { @MainActor in self?.clipFinished(gen) }
        }
        if !player.isPlaying && pausedForYou == nil { player.play() }   // stay paused while you talk
    }

    /// After an engine restart: play whatever hadn't finished, in order.
    private func rescheduleUnplayed() {
        clipGeneration += 1
        clipsPending = 0
        loudness.removeAll()
        for buffer in unplayed { schedule(buffer) }
    }

    nonisolated private static func schedule(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode,
                                             done: @escaping @Sendable () -> Void) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in done() }
    }

    #if DEBUG
    /// Debug: launch with `-AstraSpeechClip <wav>` to run a clip through the real
    /// speech player, silently and without the mic, and watch the ball follow it.
    private func rehearse(_ path: String) async {
        guard phase == .off, let wav = FileManager.default.contents(atPath: path) else { return }
        audio.attach(player)
        audio.connect(player, to: audio.mainMixerNode, format: clipFormat)
        player.volume = 0
        do { try audio.start() } catch { return NSLog("rehearse: %@", "\(error)") }
        replyComplete = false
        phase = .speaking
        while !Task.isCancelled {
            playClip(wav)
            playClip(wav)      // two in a row: the second must follow on from the first
            for _ in 0..<130 where clipsPending > 0 {
                try? await Task.sleep(for: .milliseconds(200))
                NSLog("rehearse: %.2f s, level %.2f, clips %d", playerSeconds ?? -1, speechLevel, clipsPending)
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
    #endif

    private func clipFinished(_ gen: Int) {
        guard gen == clipGeneration else { return }
        clipsPending = max(0, clipsPending - 1)
        if !unplayed.isEmpty { unplayed.removeFirst() }
        if !isTalking { voiceWentQuiet() }
    }

    private func stopPlayback() {
        pausedForYou = nil
        loudSince = nil
        clipGeneration += 1
        clipsPending = 0
        unplayed.removeAll()
        loudness.removeAll()
        player.stop()
    }

    /// Fallback: the phone's own voice, when the server's voice isn't available.
    private func sayLocally(_ text: String) {
        let clean = text.replacingOccurrences(of: "[*#_`>]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        speaker.speak(clean)
        startSpeaking()
    }

    private func startSpeaking() {
        guard phase != .speaking else { return }
        phase = .speaking
        // Keep listening while talking, so you can cut in (echo cancellation
        // keeps Astra from hearing itself).
        if canBeInterrupted { startRecognition() }
    }

    static func decodeWAV(_ data: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let bytes = [UInt8](data)
        guard bytes.count > 44, bytes[0...3] == [0x52, 0x49, 0x46, 0x46] else { return nil }
        func u32(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24 }
        var offset = 12
        while offset + 8 <= bytes.count {
            let id = String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
            let size = u32(offset + 4)
            if id == "data" {
                let start = offset + 8
                let frames = min(size, bytes.count - start) / 2
                guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                      let out = buffer.floatChannelData?[0] else { return nil }
                buffer.frameLength = AVAudioFrameCount(frames)
                for i in 0..<frames {
                    let lo = UInt16(bytes[start + 2 * i]), hi = UInt16(bytes[start + 2 * i + 1])
                    out[i] = Float(Int16(bitPattern: lo | hi << 8)) / 32768
                }
                return buffer
            }
            offset += 8 + size + (size & 1)
        }
        return nil
    }

    // MARK: - Recognition

    private func startRecognition() {
        if usingNewRecognizer {
            startAnalyzerSession()
            return
        }
        guard let recognizer else { return }
        task?.cancel()
        generation += 1
        let gen = generation

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true   // private + works offline
        }
        mic.setRequest(request)
        taskStarted = Date()
        task = Self.makeTask(recognizer, request) { [weak self] text, done in
            Task { @MainActor in self?.onTranscript(text, done: done, gen: gen) }
        }
    }

    /// Stops listening (either recognizer); late results are ignored.
    private func stopRecognition() {
        generation += 1
        task?.cancel()
        task = nil
        mic.setRequest(nil)
        mic.setAnalyzerInput(nil, format: nil)
        analyzerTask?.cancel()
        analyzerTask = nil
        if let old = analyzer {
            analyzer = nil
            Task { await old.cancelAndFinishNow() }
        }
    }

    /// Checks the new recognizer is supported here and its English model is
    /// installed (downloading it once if needed). False means use the old one.
    private func prepareNewRecognizer() async -> Bool {
        let english = Locale(identifier: "en-US")
        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: english),
           await prepare(Self.makeDictation(locale), locale: locale) {
            usesDictation = true
            return true
        }
        usesDictation = false
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: english) else { return false }
        return await prepare(Self.makeTranscriber(locale), locale: locale)
    }

    private func prepare(_ probe: any SpeechModule, locale: Locale) async -> Bool {
        do {
            if let install = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                try await install.downloadAndInstall()
            }
        } catch {
            return false
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe]) else { return false }
        analyzerLocale = locale
        analyzerFormat = format
        return true
    }

    static func makeDictation(_ locale: Locale) -> DictationTranscriber {
        DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [],
                             reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
    }

    private static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [],
                          reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    }

    /// A fresh listening session with the new recognizer. Partial ("volatile")
    /// results update as you speak; finished phrases are locked in.
    private func startAnalyzerSession() {
        guard let locale = analyzerLocale, let format = analyzerFormat else { return }
        stopRecognition()
        let gen = generation
        let dictation = usesDictation ? Self.makeDictation(locale) : nil
        let transcriber = usesDictation ? nil : Self.makeTranscriber(locale)
        let modules: [any SpeechModule] = [dictation as (any SpeechModule)?, transcriber].compactMap { $0 }
        let analyzer = SpeechAnalyzer(modules: modules)
        let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.analyzer = analyzer
        mic.setAnalyzerInput(feed, format: format)
        taskStarted = Date()
        analyzerTask = Task { [weak self] in
            do {
                let context = AnalysisContext()
                context.contextualStrings[.general] = SpeechWords.all
                try await analyzer.setContext(context)
                try await analyzer.start(inputSequence: input)
                var finished = ""
                @MainActor func take(_ text: AttributedString, isFinal: Bool) {
                    var heard = Self.join(finished, String(text.characters))
                    if isFinal { finished = heard }
                    heard = heard.trimmingCharacters(in: .whitespaces)
                    self?.onTranscript(heard, done: false, gen: gen)
                }
                if let dictation {
                    for try await result in dictation.results { take(result.text, isFinal: result.isFinal) }
                } else if let transcriber {
                    for try await result in transcriber.results { take(result.text, isFinal: result.isFinal) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.onTranscript(nil, done: true, gen: gen)
            }
        }
    }

    nonisolated static func join(_ a: String, _ b: String) -> String {
        guard !a.isEmpty else { return b }
        guard !b.isEmpty else { return a }
        return a.hasSuffix(" ") || b.hasPrefix(" ") ? a + b : a + " " + b
    }

    nonisolated private static func makeTask(
        _ recognizer: SFSpeechRecognizer,
        _ request: SFSpeechAudioBufferRecognitionRequest,
        _ callback: @escaping @Sendable (String?, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            callback(result?.bestTranscription.formattedString, (result?.isFinal ?? false) || error != nil)
        }
    }

    private func onTranscript(_ text: String?, done: Bool, gen: Int) {
        guard gen == generation else { return }
        if let text {
            switch phase {
            case .armed:
                if let command = Self.textAfterWakeWord(text) {
                    beginListening(followUp: false)
                    updateCommand(command)
                }
            case .listening:
                // In a follow-up you don't need the wake word, but if you say
                // it anyway it isn't part of the question.
                updateCommand(Self.textAfterWakeWord(text) ?? (followUp ? text : ""))
            case .speaking:
                // You started talking over Astra: stop and listen. Once your
                // voice has paused it, one real word is enough.
                let confirmed = pausedForYou != nil && Self.newWords(text, notIn: replyText) >= 1
                if confirmed || Self.isInterruption(text, whileSaying: replyText) {
                    stopReply()
                    beginListening(followUp: true)
                    updateCommand(text)
                }
            default:
                break
            }
        }
        guard done else { return }
        // The recognizer ended this task (silence, timeout or error).
        if phase == .listening, !liveText.isEmpty {
            finishCommand()
        } else if phase == .armed || phase == .listening || (phase == .speaking && canBeInterrupted) {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                if gen == generation { startRecognition() }
            }
        }
    }

    /// Real speech from you, not leftover echo of Astra's own words.
    static func isInterruption(_ heard: String, whileSaying reply: String) -> Bool {
        let words = heard.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard words.count >= 3 else { return false }
        let replyWords = Set(reply.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init))
        let echoed = words.filter(replyWords.contains).count
        return Double(echoed) / Double(words.count) < 0.4
    }

    /// Mostly Astra's own words coming back through the mic.
    static func isEcho(_ heard: String, of reply: String) -> Bool {
        let words = heard.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard !words.isEmpty, !reply.isEmpty else { return false }
        let replyWords = Set(reply.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init))
        let echoed = words.filter(replyWords.contains).count
        return Double(echoed) / Double(words.count) >= 0.6
    }

    /// "hey astra turn the lights off" -> "turn the lights off"; nil if no wake word.
    static func textAfterWakeWord(_ text: String) -> String? {
        let lower = text.lowercased()
        let wake = /\b(?:hey |hi |ok |okay )?(?:astra|astro|ostra|astrah|astra's)\b[,.!?]?/
        guard let match = lower.matches(of: wake).last else { return nil }
        let rest = lower[match.range.upperBound...]
        return String(rest).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private func updateCommand(_ command: String) {
        let cleaned = command.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if cleaned != liveText {
            liveText = cleaned
            lastHeard = Date()
        }
    }

    // MARK: - Conversation flow

    private func beginListening(followUp: Bool, limit: TimeInterval? = nil) {
        let starting = phase == .armed
        phase = .listening
        self.followUp = followUp
        listenLimit = limit ?? (followUp ? questionTimeout : wakeTimeout)
        liveText = ""
        listenStarted = Date()
        lastHeard = Date()
        if starting {
            conversationStarts += 1
            AudioServicesPlaySystemSound(1113)   // soft "begin" chime
        }
    }

    /// Longer patience when you trail off mid-thought.
    private func silenceNeeded(after text: String) -> TimeInterval {
        let last = text.lowercased().split { !$0.isLetter && $0 != "'" }.last.map(String.init) ?? ""
        return Self.fillers.contains(last) ? midThoughtSilence : endOfSpeechSilence
    }

    /// Only "um", "uh"...: not something to answer.
    static func isOnlyFiller(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        return !words.isEmpty && words.allSatisfy { fillers.contains($0) }
    }

    private func finishCommand() {
        let command = liveText
        // "Um..." alone isn't a question; keep listening.
        if Self.isOnlyFiller(command) {
            liveText = ""
            lastHeard = Date()
            listenStarted = Date()
            startRecognition()
            return
        }
        liveText = ""
        // Right after Astra spoke, its own words can echo back into the mic.
        if followUp, Date().timeIntervalSince(stoppedTalkingAt) < 6, Self.isEcho(command, of: lastReply) {
            startRecognition()
            lastHeard = Date()
            return
        }
        // A few seconds of your voice, so the server can tell who's talking.
        let lead = followUp ? 0 : wakeLeadIn
        let voiceClip = mic.recentAudio(seconds: min(Date().timeIntervalSince(listenStarted) + lead, maxVoiceClip))
        phase = .thinking
        stopRecognition()
        append(ChatLine(fromAstra: false, text: command.prefix(1).uppercased() + command.dropFirst()))

        replyText = ""
        switch handler?(command, voiceClip) ?? .end {
        case .end:
            endConversation()
        case .say(let reply):
            replyComplete = true
            replyText = reply
            append(ChatLine(fromAstra: true, text: reply))
            sayLocally(reply)
        case .stream(let events):
            replyComplete = false
            replyTask = Task { await play(events) }
        }
    }

    /// Shows a reply as it streams in and plays its sentences as they arrive.
    private func play(_ events: AsyncThrowingStream<BrainEvent, Error>) async {
        var lineIndex: Int?
        var shown = ""
        var clips = 0
        var fallbackText: String?

        func show(_ text: String) {
            shown = text
            replyText = text
            if let i = lineIndex, history.indices.contains(i) {
                history[i].text = text
            } else {
                append(ChatLine(fromAstra: true, text: text))
                lineIndex = history.count - 1
            }
        }

        do {
            for try await event in events {
                switch event {
                case .heard:
                    break
                case .text(let delta):
                    show(shown + delta)
                case .audio(let wav):
                    clips += 1
                    playClip(wav)
                case .done(let text, let audioChunks):
                    show(text)
                    if audioChunks == 0 { fallbackText = text }
                case .failed(let message, let audioChunks):
                    if lineIndex != nil && !shown.isEmpty { lineIndex = nil; shown = "" }
                    show(message)
                    if audioChunks == 0 { fallbackText = message }
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            let message = (error as? ConnectionManager.BrainError)?.spoken ?? "Sorry, something went wrong on my end."
            lineIndex = nil
            show(message)
            fallbackText = message
        }
        guard !Task.isCancelled else { return }
        // No voice from the server (it's offline or still loading): use the phone's.
        if let fallbackText, clips == 0 { sayLocally(fallbackText) }
        replyComplete = true
        if !isTalking { voiceWentQuiet() }
    }

    private func stopReply() {
        replyTask?.cancel()
        replyTask = nil
        replyComplete = true
        speaker.stop()
        stopPlayback()
    }

    /// Astra went quiet; the conversation moves on once the whole reply is in.
    private func voiceWentQuiet() {
        guard replyComplete, !isTalking, phase == .speaking || phase == .thinking else { return }
        replyTask = nil
        lastReply = replyText
        stoppedTalkingAt = Date()
        if !announcements.isEmpty {
            let (text, wav) = announcements.removeFirst()
            phase = .listening   // let the reminder in
            announce(text, wav: wav)
            return
        }
        // Only keep listening if Astra asked you something; otherwise it's
        // done until you say "Astra" again (so talking in the room is ignored).
        if Self.endsWithQuestion(lastReply) {
            startRecognition()
            beginListening(followUp: true, limit: questionTimeout)
        } else {
            endConversation()
        }
    }

    nonisolated static func endsWithQuestion(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\"'”’)")))
        return trimmed.hasSuffix("?")
    }

    private func endConversation() {
        guard phase != .armed else { return }
        stopReply()
        phase = .armed
        followUp = false
        liveText = ""
        conversationEnds += 1
        startRecognition()
    }

    private func append(_ line: ChatLine) {
        history.append(line)
        if history.count > 30 { history.removeFirst(history.count - 30) }
    }

    private func startMonitor() {
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                self?.tick()
            }
        }
    }

    private func tick() {
        let now = Date()
        // Watchdog: the mic delivers audio many times a second; silence from
        // it means the engine stopped.
        if phase != .off, !audio.isRunning || mic.secondsSinceLastBuffer > 2 {
            recoverEngine()
        }
        // Paused for a sound that turned out not to be you talking: carry on.
        if let paused = pausedForYou, phase == .speaking, now.timeIntervalSince(paused) > Self.falseAlarmResume {
            pausedForYou = nil
            player.play()
        }
        switch phase {
        case .listening:
            if !liveText.isEmpty, now.timeIntervalSince(lastHeard) > silenceNeeded(after: liveText) {
                finishCommand()
            } else if liveText.isEmpty,
                      now.timeIntervalSince(listenStarted) > listenLimit {
                endConversation()
            }
        case .armed:
            // Recognition tasks don't run forever; recycle quietly.
            if now.timeIntervalSince(taskStarted) > taskRecycle { startRecognition() }
        default:
            break
        }
    }

    nonisolated private static func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }
}

/// Receives mic buffers on the audio thread: feeds the recognizer, measures
/// loudness, and keeps the last few seconds as 16 kHz mono PCM so a clip of
/// each command can be sent for speaker recognition.
final class MicTap: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var counter = 0
    var onLevel: (@Sendable (Float) -> Void)?

    private static let rate = 16000.0
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MicTap.rate, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var ring = [Int16](repeating: 0, count: Int(MicTap.rate) * 30)
    private var writeIndex = 0
    private var filled = 0

    func setRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request?.endAudio()
        self.request = request
        lock.unlock()
    }

    // The new recognizer wants audio in its own format, as AnalyzerInput.
    private var analyzerFeed: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerFormat: AVAudioFormat?
    private var analyzerConverter: AVAudioConverter?

    func setAnalyzerInput(_ feed: AsyncStream<AnalyzerInput>.Continuation?, format: AVAudioFormat?) {
        lock.lock()
        analyzerFeed?.finish()
        analyzerFeed = feed
        analyzerFormat = format
        lock.unlock()
    }

    private func feedAnalyzer(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let feed = analyzerFeed, format = analyzerFormat
        lock.unlock()
        guard let feed, let format else { return }
        if analyzerConverter == nil || analyzerConverter?.inputFormat != buffer.format
            || analyzerConverter?.outputFormat != format {
            analyzerConverter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter = analyzerConverter,
              let out = Self.convert(buffer, with: converter, to: format) else { return }
        feed.yield(AnalyzerInput(buffer: out))
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter,
                                to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        nonisolated(unsafe) var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    private var lastBuffer = Date()

    /// How long since the mic last delivered audio.
    var secondsSinceLastBuffer: TimeInterval { lock.withLock { Date().timeIntervalSince(lastBuffer) } }

    func markAlive() { lock.withLock { lastBuffer = Date() } }

    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        lastBuffer = Date()
        let request = self.request
        counter += 1
        let report = counter % 2 == 0
        lock.unlock()
        request?.append(buffer)
        feedAnalyzer(buffer)
        record(buffer)

        guard let samples = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        var sum: Float = 0
        var peak: Float = 0
        for i in 0..<n {
            let x = samples[i]
            sum += x * x
            peak = max(peak, abs(x))
        }
        let rms = sqrt(sum / Float(n))
        trackBurst(peak: peak, rms: rms, frames: n, rate: buffer.format.sampleRate)
        guard report else { return }
        let db = 20 * log10(max(rms, 1e-6))
        onLevel?(max(0, min(1, (db + 55) / 40)))
    }

    // MARK: Loud bursts (for clap detection)

    /// A stretch of loud sound: claps are short and spiky (high peak, quick decay).
    struct Burst: Sendable {
        let peak: Float
        let rms: Float
        let duration: Double
        var crest: Float { rms > 0 ? peak / rms : 0 }
    }
    var onBurst: (@Sendable (Burst) -> Void)?
    private var burstFrames = 0
    private var burstPeak: Float = 0
    private var burstRMS: Float = 0
    private var quietFrames = 0
    static let burstPeakLevel: Float = 0.12     // ~ -18 dBFS: anything this sharp is worth a look
    static let burstMaxSeconds = 0.6

    private func trackBurst(peak: Float, rms: Float, frames: Int, rate: Double) {
        let loud = peak >= Self.burstPeakLevel
        if loud {
            burstFrames += frames
            burstPeak = max(burstPeak, peak)
            burstRMS = max(burstRMS, rms)
            quietFrames = 0
        } else if burstFrames > 0 {
            quietFrames += frames
            // A clap's tail can dip and return; allow ~20 ms of quiet inside a burst.
            if Double(quietFrames) / rate > 0.02 { endBurst(rate: rate) }
        }
        if Double(burstFrames) / rate > Self.burstMaxSeconds { endBurst(rate: rate) }   // long: speech/music
    }

    private func endBurst(rate: Double) {
        let burst = Burst(peak: burstPeak, rms: burstRMS, duration: Double(burstFrames) / rate)
        burstFrames = 0; burstPeak = 0; burstRMS = 0; quietFrames = 0
        onBurst?(burst)
    }

    /// The last `seconds` of audio as 16 kHz mono 16-bit little-endian PCM.
    func recentAudio(seconds: Double) -> Data {
        lock.lock()
        defer { lock.unlock() }
        let n = min(Int(seconds * Self.rate), filled)
        guard n > 0 else { return Data() }
        var out = [Int16](repeating: 0, count: n)
        let start = (writeIndex - n + ring.count) % ring.count
        for i in 0..<n { out[i] = ring[(start + i) % ring.count].littleEndian }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func record(_ buffer: AVAudioPCMBuffer) {
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter, buffer.frameLength > 0 else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.rate / buffer.format.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        nonisolated(unsafe) var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let samples = out.int16ChannelData?[0] else { return }
        let n = Int(out.frameLength)
        lock.lock()
        for i in 0..<n {
            ring[writeIndex] = samples[i]
            writeIndex = (writeIndex + 1) % ring.count
        }
        filled = min(filled + n, ring.count)
        lock.unlock()
    }
}

/// The phone's built-in voice, used only when the server's voice isn't
/// available. Sentences queue up; `onIdle` fires when it's quiet.
final class Speaker: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synth = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var queued = 0
    private let voice = Speaker.bestVoice()
    var onIdle: (@Sendable () -> Void)?

    var isBusy: Bool { lock.withLock { queued > 0 } }

    override init() {
        super.init()
        synth.delegate = self
    }

    func speak(_ text: String) {
        lock.withLock { queued += 1 }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = 0.52
        utterance.postUtteranceDelay = 0.05
        utterance.prefersAssistiveTechnologySettings = false
        synth.speak(utterance)
    }

    func stop() {
        lock.withLock { queued = 0 }
        synth.stopSpeaking(at: .immediate)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished()
    }

    private func finished() {
        let idle = lock.withLock {
            queued = max(0, queued - 1)
            return queued == 0
        }
        if idle { onIdle?() }
    }

    /// Premium > Enhanced > default (Settings → Accessibility → Spoken Content → Voices).
    static func bestVoice() -> AVSpeechSynthesisVoice? {
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        return english.first { $0.quality == .premium && $0.language == "en-US" }
            ?? english.first { $0.quality == .premium }
            ?? english.first { $0.quality == .enhanced && $0.language == "en-US" }
            ?? AVSpeechSynthesisVoice(language: "en-US")
    }
}


/// Spots a double clap: two short, spiky sounds close together, with quiet
/// around them. Speech and music make longer or less spiky bursts and fail the checks.
@MainActor
@Observable
final class ClapDetector {
    @ObservationIgnored var onTripleClap: (() -> Void)?
    /// Sends each loud sound's measurements to the server log (for tuning).
    @ObservationIgnored var onMeasure: ((MicTap.Burst, Bool) -> Void)?
    /// Claps counted so far (0–2), for the little on-screen counter.
    private(set) var count = 0

    // Tuned from real claps on the 16 Pro (2026-11-16): claps peaked 0.12–0.99 with a
    // peak-to-RMS "spikiness" of 14–23; audio arrives in 0.1 s chunks.
    var minPeak: Float = 0.12
    var maxDuration = 0.21
    var minCrest: Float = 5
    private let cooldown: TimeInterval = 3.0

    private var claps: [Date] = []
    private var lastLoud = Date.distantPast       // any loud sound, clap or not
    private var lastToggle = Date.distantPast
    private var pending: Task<Void, Never>?
    private var resetCount: Task<Void, Never>?

    /// Two claps, 0.15–0.8 s apart, with nothing loud just before or after
    /// (so music, a third clap or a door bang doesn't flick the lights).
    private let minGap: TimeInterval = 0.15
    private let maxGap: TimeInterval = 0.8
    private let quietAround: TimeInterval = 0.5

    func isClap(_ b: MicTap.Burst) -> Bool {
        b.peak >= minPeak && b.duration <= maxDuration && b.crest >= minCrest
    }

    func hear(_ burst: MicTap.Burst, enabled: Bool) {
        let clap = isClap(burst)
        onMeasure?(burst, clap)
        let now = Date()
        defer { lastLoud = now }
        guard enabled, now.timeIntervalSince(lastToggle) > cooldown else { return }
        guard clap else {
            pending?.cancel()                         // something else loud: not a double clap
            claps.removeAll()
            show(0)
            return
        }
        if let first = claps.first, now.timeIntervalSince(first) <= maxGap {
            claps.append(now)
        } else {
            // A new first clap only counts if it wasn't part of other noise.
            guard now.timeIntervalSince(lastLoud) > quietAround else { claps.removeAll(); show(0); return }
            claps = [now]
        }
        show(claps.count)
        if claps.count > 2 {                         // a third clap cancels
            pending?.cancel()
            claps.removeAll()
            show(0)
            return
        }
        guard claps.count == 2, claps[1].timeIntervalSince(claps[0]) >= minGap else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(self.quietAround))   // nothing loud right after
            guard !Task.isCancelled else { return }
            self.claps.removeAll()
            self.lastToggle = Date()
            self.onTripleClap?()
        }
    }

    private func show(_ n: Int) {
        count = n
        resetCount?.cancel()
        guard n > 0 else { return }
        resetCount = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.count = 0 }
        }
    }
}
