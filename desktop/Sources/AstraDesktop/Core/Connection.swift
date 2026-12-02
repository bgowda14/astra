import Foundation
import Observation

/// One piece of a reply from the brain.
enum BrainEvent: Sendable {
    case text(String)
    case audio(Data)
    case done(text: String, audioChunks: Int)
    case failed(message: String, audioChunks: Int)
}

/// The WebSocket link to astra-core, the same protocol the phones use
/// (adapted from ios/.../ConnectionManager.swift). The Mac says hello with the
/// owner's key, so the server treats everything asked here as the owner's.
@MainActor
@Observable
final class Connection {
    enum Status: Equatable { case disconnected, connecting, connected }

    struct BrainError: Error {
        let spoken: String
        static let offline = BrainError(spoken: "I can't reach my brain on the home server right now.")
        static let timeout = BrainError(spoken: "My brain is taking too long to answer. Try again in a moment.")
        static let noServer = BrainError(spoken: "I don't know where my server is. Run mac/install.sh first.")
    }

    private(set) var status: Status = .disconnected
    /// The server agreed this Mac is the owner's (the right key, from one of your devices).
    private(set) var ownerDevice = false
    private(set) var serverVersion = ""
    /// Round trip to the server, from the last ping.
    private(set) var latencyMs: Int?
    /// Names the speech recognizer should expect (song titles), from the server.
    private(set) var words: [String] = []

    private var task: URLSessionWebSocketTask?
    private var loop: Task<Void, Never>?
    private var retryDelay: Double = 2
    private var pending: [String: AsyncThrowingStream<BrainEvent, Error>.Continuation] = [:]
    private var lastEvent: [String: Date] = [:]

    // MARK: What the server reports

    struct CameraState: Equatable {
        var mode = "home", online = false
        var lastPerson: Date?, lastCat: Date?
        var privacy: Bool?
        var live = false
        var isAway: Bool { mode == "away" }
    }
    private(set) var camera = CameraState()

    struct CalendarEvent: Identifiable, Equatable {
        let id: String
        let title: String
        let start: Date
        let end: Date?
        let allDay: Bool
        let location: String
        var isOver: Bool { (end ?? start.addingTimeInterval(allDay ? 86_400 : 3_600)) < Date() }
    }
    private(set) var events: [CalendarEvent] = []

    struct WeatherNow: Equatable {
        var temp = 0, high = 0, low = 0, rain = 0
        var condition = "", symbol = "cloud.fill", place = ""
    }
    private(set) var weather: WeatherNow?

    struct Song: Equatable { var title = "", artist = "", art = ""; var durationMs = 0 }
    struct MusicState: Equatable {
        var signedIn = false, playing = false
        var track: Song?
        var device = "", error = ""
        var progressMs = 0
        var receivedAt = Date()
        func progress(at now: Date) -> Int {
            guard let track else { return 0 }
            let moved = playing ? Int(now.timeIntervalSince(receivedAt) * 1000) : 0
            return min(progressMs + moved, track.durationMs)
        }
    }
    private(set) var music = MusicState()

    struct AstraTimer: Identifiable, Equatable { let id: String; let label: String; let ends: Date }
    private(set) var timers: [AstraTimer] = []

    struct Todo: Identifiable, Equatable { let id: String; let text: String; let due: String; let fromInstinct: Bool }
    private(set) var todos: [Todo] = []

    var onReminder: (@MainActor (String, Data?) -> Void)?
    var onCameraAlert: (@MainActor (String) -> Void)?
    var onLightsState: (@MainActor ([[String: Any]]) -> Void)?

    var isConnected: Bool { status == .connected && task != nil }

    // MARK: Things to ask the server

    func setLights(_ macs: [String]?, on: Bool?, hue: Double?, saturation: Double?, brightness: Double?) {
        var msg: [String: Any] = ["type": "lights"]
        if let macs { msg["bulbs"] = macs }
        if let on { msg["on"] = on }
        if let hue { msg["hue"] = hue }
        if let saturation { msg["saturation"] = saturation }
        if let brightness { msg["brightness"] = brightness }
        sendAny(msg)
    }

    func musicControl(_ action: String) {
        if action == "toggle" {
            music.progressMs = music.progress(at: Date())
            music.receivedAt = Date()
            music.playing.toggle()
        }
        sendAny(["type": "music_control", "action": action])
    }

    func setCameraMode(away: Bool) {
        camera.mode = away ? "away" : "home"
        sendAny(["type": "camera_mode", "mode": camera.mode])
    }

    private(set) var wantsLive = false
    func setCameraLive(_ on: Bool) {
        wantsLive = on
        sendAny(["type": "camera_live", "on": on])
    }

    func cancelTimer(_ timer: AstraTimer) { sendAny(["type": "timer_cancel", "label": timer.label]) }

    func markTodoDone(_ id: String) {
        todos.removeAll { $0.id == id }
        sendAny(["type": "todo_done", "id": id])
    }

    func refresh() { sendAny(["type": "lights_get"]) }

    /// What you said or typed (and a clip of your voice) to the brain; the reply streams back.
    func ask(_ text: String, voice: Data) -> AsyncThrowingStream<BrainEvent, Error> {
        request(type: "utterance", text: text, voice: voice)
    }

    /// The Mac answered by itself (lights): the brain says it in Astra's voice.
    func speak(_ text: String, voice: Data, heard: String) -> AsyncThrowingStream<BrainEvent, Error> {
        request(type: "speak", text: text, voice: voice, heard: heard)
    }

    // MARK: The link

    func connect() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.runSession()
                guard let delay = self?.retryDelay else { return }
                try? await Task.sleep(for: .seconds(delay))
                self?.retryDelay = min(delay * 2, 15)
            }
        }
    }

    /// Reconnect right away (the Mac woke up, the network came back).
    func reconnectNow() {
        guard status != .connected else { return }
        retryDelay = 2
        loop?.cancel()
        loop = nil
        task?.cancel(with: .goingAway, reason: nil)
        connect()
    }

    private func request(type: String, text: String, voice: Data, heard: String = "") -> AsyncThrowingStream<BrainEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<BrainEvent, Error>.makeStream()
        guard isConnected else {
            continuation.finish(throwing: AstraSettings.server == nil ? BrainError.noServer : BrainError.offline)
            return stream
        }
        let id = UUID().uuidString
        pending[id] = continuation
        lastEvent[id] = Date()
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.pending[id] = nil
                self?.lastEvent[id] = nil
            }
        }
        var message: [String: Any] = ["type": type, "id": id, "text": text]
        if !heard.isEmpty { message["heard"] = heard }
        if !voice.isEmpty { message["audio"] = voice.base64EncodedString() }
        sendAny(message)
        Task { [weak self] in   // give up if the brain goes quiet
            while let self, let last = self.lastEvent[id] {
                if Date().timeIntervalSince(last) > 25 {
                    self.pending.removeValue(forKey: id)?.finish(throwing: BrainError.timeout)
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        return stream
    }

    private func sendAny(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let json = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(json)) { _ in }
    }

    private func runSession() async {
        guard let url = AstraSettings.webSocketURL else {
            status = .disconnected
            retryDelay = 15
            return
        }
        status = .connecting
        let task = URLSession.shared.webSocketTask(with: url)
        task.maximumMessageSize = 8 * 1024 * 1024
        self.task = task
        task.resume()
        let connectTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled, self?.status == .connecting { task.cancel(with: .goingAway, reason: nil) }
        }
        defer { connectTimer.cancel() }
        var pinger: Task<Void, Never>?
        do {
            var hello: [String: Any] = ["type": "hello", "client": "astra-mac", "brief": false]
            if let key = AstraSettings.ownerKey { hello["owner_key"] = key }
            let data = try JSONSerialization.data(withJSONObject: hello)
            try await task.send(.string(String(decoding: data, as: UTF8.self)))
            connectTimer.cancel()
            status = .connected
            retryDelay = 2
            refresh()
            if wantsLive { sendAny(["type": "camera_live", "on": true]) }
            pinger = Task { [weak self] in
                while !Task.isCancelled {
                    self?.sendAny(["type": "ping", "t": Date().timeIntervalSince1970])
                    try? await Task.sleep(for: .seconds(15))
                }
            }
            while !Task.isCancelled {
                switch try await task.receive() {
                case .string(let text): handle(Data(text.utf8))
                case .data(let data): handle(data)
                @unknown default: break
                }
            }
        } catch {
            guard self.task === task else { task.cancel(with: .goingAway, reason: nil); pinger?.cancel(); return }
            status = .disconnected
        }
        pinger?.cancel()
        task.cancel(with: .goingAway, reason: nil)
        if self.task === task { self.task = nil }
        ownerDevice = false
        latencyMs = nil
        for continuation in pending.values { continuation.finish(throwing: BrainError.offline) }
        pending.removeAll()
    }

    private func handle(_ data: Data) {
        guard let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String else { return }
        let id = msg["id"] as? String ?? ""
        if pending[id] != nil { lastEvent[id] = Date() }
        let chunks = msg["audio_chunks"] as? Int ?? 0
        func date(_ key: String) -> Date? { (msg[key] as? Double).map { Date(timeIntervalSince1970: $0) } }
        switch type {
        case "reply_delta":
            if let text = msg["text"] as? String { pending[id]?.yield(.text(text)) }
        case "reply_audio":
            if let b64 = msg["audio"] as? String, let wav = Data(base64Encoded: b64) { pending[id]?.yield(.audio(wav)) }
        case "reply_done":
            let continuation = pending.removeValue(forKey: id)
            continuation?.yield(.done(text: msg["text"] as? String ?? "", audioChunks: chunks))
            continuation?.finish()
        case "reply_error":
            let continuation = pending.removeValue(forKey: id)
            continuation?.yield(.failed(message: msg["message"] as? String ?? BrainError.offline.spoken, audioChunks: chunks))
            continuation?.finish()
        case "welcome":
            ownerDevice = msg["owner_device"] as? Bool ?? false
            serverVersion = msg["version"] as? String ?? ""
            words = msg["words"] as? [String] ?? []
        case "pong":
            if let t = msg["t"] as? Double { latencyMs = Int((Date().timeIntervalSince1970 - t) * 1000) }
        case "camera_state":
            camera = CameraState(mode: msg["mode"] as? String ?? "home", online: msg["online"] as? Bool ?? false,
                                 lastPerson: date("last_person"), lastCat: date("last_cat"),
                                 privacy: msg["privacy"] as? Bool, live: msg["live"] as? Bool ?? false)
        case "weather_state":
            if let temp = msg["temp"] as? Int {
                weather = WeatherNow(temp: temp, high: msg["high"] as? Int ?? temp, low: msg["low"] as? Int ?? temp,
                                     rain: msg["rain"] as? Int ?? 0, condition: msg["condition"] as? String ?? "",
                                     symbol: msg["symbol"] as? String ?? "cloud.fill", place: msg["place"] as? String ?? "")
            }
        case "timers":
            timers = (msg["items"] as? [[String: Any]] ?? []).compactMap { t in
                guard let id = t["id"] as? String, let ends = t["ends"] as? Double else { return nil }
                return AstraTimer(id: id, label: t["label"] as? String ?? "", ends: Date(timeIntervalSince1970: ends))
            }
        case "music_state":
            var track: Song?
            if let d = msg["track"] as? [String: Any], let title = d["title"] as? String {
                track = Song(title: title, artist: d["artist"] as? String ?? "", art: d["art"] as? String ?? "",
                             durationMs: d["duration_ms"] as? Int ?? 0)
            }
            music = MusicState(signedIn: msg["signed_in"] as? Bool ?? false, playing: msg["playing"] as? Bool ?? false,
                               track: track, device: msg["device"] as? String ?? "", error: msg["error"] as? String ?? "",
                               progressMs: msg["progress_ms"] as? Int ?? 0, receivedAt: Date())
        case "calendar_state":
            events = (msg["events"] as? [[String: Any]] ?? []).compactMap { e in
                guard let title = e["title"] as? String, let start = e["start"] as? Double else { return nil }
                return CalendarEvent(id: "\(title)-\(start)", title: title, start: Date(timeIntervalSince1970: start),
                                     end: (e["end"] as? Double).map { Date(timeIntervalSince1970: $0) },
                                     allDay: e["all_day"] as? Bool ?? false, location: e["location"] as? String ?? "")
            }
        case "priorities_state":
            todos = (msg["todos"] as? [[String: Any]] ?? []).compactMap { t in
                guard let id = t["id"] as? String, let text = t["text"] as? String else { return nil }
                return Todo(id: id, text: text, due: t["due"] as? String ?? "",
                            fromInstinct: (t["source"] as? String) == "instinct")
            }
        case "camera_alert":
            if let text = msg["text"] as? String { onCameraAlert?(text) }
        case "lights_state":
            if let bulbs = msg["bulbs"] as? [[String: Any]] { onLightsState?(bulbs) }
        case "reminder":
            if let text = msg["text"] as? String {
                onReminder?(text, (msg["audio"] as? String).flatMap { Data(base64Encoded: $0) })
            }
        default:
            break
        }
    }
}

extension Connection {
    /// Made-up sample data for screenshots (`Astra --snapshot path --demo`), so no real
    /// calendar or to-dos end up in pictures.
    func loadDemo() {
        let today = Calendar.current.startOfDay(for: Date())
        func at(_ h: Int, _ m: Int = 0) -> Date { today.addingTimeInterval(Double(h * 3600 + m * 60)) }
        weather = WeatherNow(temp: 68, high: 74, low: 55, rain: 0, condition: "Partly cloudy",
                             symbol: "cloud.sun.fill", place: "")
        events = [
            CalendarEvent(id: "1", title: "Design review", start: at(23), end: at(23, 45), allDay: false,
                          location: "Studio"),
            CalendarEvent(id: "2", title: "Gym", start: at(23, 50), end: nil, allDay: false, location: ""),
        ]
        todos = [
            Todo(id: "1", text: "Water the plants", due: "today", fromInstinct: false),
            Todo(id: "2", text: "Order more coffee beans", due: "", fromInstinct: false),
        ]
        timers = [AstraTimer(id: "1", label: "pasta", ends: Date().addingTimeInterval(7 * 60 + 42))]
        music = MusicState(signedIn: true, playing: true,
                           track: Song(title: "Midnight Drive", artist: "Neon Coast", art: "", durationMs: 214_000),
                           device: "Living room", error: "", progressMs: 81_000, receivedAt: Date())
    }
}
