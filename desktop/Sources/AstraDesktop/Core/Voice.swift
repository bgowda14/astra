import AVFoundation
import Speech

/// The Mac's ears and mouth. The mic runs only while you're talking to Astra
/// (its own engine, stopped straight after), speech is turned into words on the
/// Mac (Apple's on-device recognizer), and Astra's replies play on a separate
/// output engine whose loudness drives the core's animation.
@MainActor
final class MacVoice {
    enum Problem: Error { case noMic, noRecognizer }

    private var micEngine: AVAudioEngine?
    private let tap = MicTap()
    private let heard = Heard()
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    private let playEngine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    private let meter = OutputMeter()
    private var ends = Date.distantPast
    private let synth = AVSpeechSynthesizer()
    private var playbackReady = false

    static func askPermission() async -> Bool {
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        let speech = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
        return mic && speech
    }

    static var hasPermission: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    // MARK: Listening

    var isListening: Bool { micEngine != nil }

    func startListening(words: [String]) throws {
        stopListening()
        guard let recognizer, recognizer.isAvailable else { throw Problem.noRecognizer }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else { throw Problem.noMic }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        request.contextualStrings = Array(words.prefix(100))
        let turn = heard.clear()
        tap.reset()
        tap.setRequest(request)
        Self.wire(input, format: micFormat, tap: tap, heard: heard)
        engine.prepare()
        try engine.start()
        task = Self.recognize(recognizer, request, into: heard, turn: turn)
        micEngine = engine
    }

    /// What's been heard so far, how loud the mic is, and whether the recognizer is done.
    func snapshot() -> (text: String, level: Double, final: Bool) { heard.snapshot }

    /// The last few seconds of your voice, 16 kHz mono PCM, for the server.
    func clip(seconds: Double) -> Data { tap.recentAudio(seconds: seconds) }

    /// Stops the mic; the recognizer gets a moment to finish its last words.
    func stopListening() {
        tap.setRequest(nil)
        if let engine = micEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        micEngine = nil
    }

    func cancelRecognition() {
        task?.cancel()
        task = nil
    }

    // MARK: Speaking

    private func preparePlayback() {
        guard !playbackReady else {
            if !playEngine.isRunning { try? playEngine.start() }
            return
        }
        playbackReady = true
        playEngine.attach(player)
        playEngine.connect(player, to: playEngine.mainMixerNode, format: format)
        Self.meter(playEngine.mainMixerNode, into: meter)
        playEngine.prepare()
        try? playEngine.start()
    }

    /// How loud Astra is right now (0...1).
    var outputLevel: Double { isSpeaking ? meter.level : 0 }

    var isSpeaking: Bool { Date() < ends || synth.isSpeaking }

    func play(_ wav: Data) {
        preparePlayback()
        guard let buffer = Self.decodeWAV(wav, format: format) else { return }
        schedule(buffer)
    }

    /// A short rising note: "go ahead".
    func chime() {
        preparePlayback()
        let frames = AVAudioFrameCount(format.sampleRate * 0.14)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = frames
        var phase = 0.0
        for i in 0..<Int(frames) {
            let along = Double(i) / Double(frames)
            phase += 2 * .pi * (along < 0.5 ? 740 : 1110) / format.sampleRate
            samples[i] = Float(sin(phase) * sin(.pi * along) * 0.12)
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        guard playEngine.isRunning else { return }
        ends = max(ends, Date()).addingTimeInterval(Double(buffer.frameLength) / format.sampleRate)
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    /// The Mac's own voice, when the server sends none.
    func sayLocally(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.5
        synth.speak(utterance)
    }

    func stopSpeaking() {
        player.stop()
        synth.stopSpeaking(at: .immediate)
        ends = .distantPast
    }

    /// Waits until everything queued has been heard (or `cut` says stop).
    func finishSpeaking(unless cut: () -> Bool) async {
        while isSpeaking || Date() < ends.addingTimeInterval(0.25), !cut() {
            try? await Task.sleep(for: .milliseconds(120))
        }
        if cut() { stopSpeaking() }
        ends = .distantPast
    }

    // MARK: Audio-thread wiring (outside the main actor)

    private nonisolated static func wire(_ input: AVAudioInputNode, format: AVAudioFormat, tap: MicTap, heard: Heard) {
        tap.onLevel = { heard.set(level: Double($0)) }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in tap.process(buffer) }
    }

    private nonisolated static func meter(_ mixer: AVAudioMixerNode, into meter: OutputMeter) {
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
            let db = 20 * log10(max(sqrt(sum / Float(buffer.frameLength)), 1e-6))
            meter.set(Double(max(0, min(1, (db + 50) / 38))))
        }
    }

    private nonisolated static func recognize(_ recognizer: SFSpeechRecognizer,
                                              _ request: SFSpeechAudioBufferRecognitionRequest,
                                              into heard: Heard, turn: Int) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            heard.set(text: result?.bestTranscription.formattedString,
                      final: result?.isFinal == true || error != nil, turn: turn)
        }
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
}

/// Mic buffers, on the audio thread: feeds the recognizer, measures loudness and
/// keeps the last ten seconds as 16 kHz mono PCM.
final class MicTap: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    var onLevel: (@Sendable (Float) -> Void)?

    private static let rate = 16000.0
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MicTap.rate, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var ring = [Int16](repeating: 0, count: Int(MicTap.rate) * 10)
    private var writeIndex = 0
    private var filled = 0

    func reset() { lock.withLock { writeIndex = 0; filled = 0 } }

    func setRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request?.endAudio()
        self.request = request
        lock.unlock()
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let request = lock.withLock { self.request }
        request?.append(buffer)
        record(buffer)
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
        let db = 20 * log10(max(sqrt(sum / Float(buffer.frameLength)), 1e-6))
        onLevel?(max(0, min(1, (db + 55) / 40)))
    }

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
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let samples = out.int16ChannelData?[0] else { return }
        lock.lock()
        for i in 0..<Int(out.frameLength) {
            ring[writeIndex] = samples[i]
            writeIndex = (writeIndex + 1) % ring.count
        }
        filled = min(filled + Int(out.frameLength), ring.count)
        lock.unlock()
    }
}

/// What the recognizer has heard, behind a lock.
final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private var level = 0.0
    private var final = false
    private var turn = 0

    func clear() -> Int {
        lock.withLock {
            turn += 1
            text = ""
            final = false
            return turn
        }
    }

    func set(text new: String?, final done: Bool, turn from: Int) {
        lock.withLock {
            guard from == turn else { return }
            if let new, !new.isEmpty { text = new }
            if done { final = true }
        }
    }

    func set(level new: Double) { lock.withLock { level = new } }

    var snapshot: (text: String, level: Double, final: Bool) { lock.withLock { (text, level, final) } }
}

final class OutputMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    func set(_ new: Double) { lock.withLock { value = value * 0.5 + new * 0.5 } }
    var level: Double { lock.withLock { value } }
}
