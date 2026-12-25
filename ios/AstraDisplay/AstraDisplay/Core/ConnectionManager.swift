import Foundation
import Observation

/// One piece of a reply from the brain.
enum BrainEvent: Sendable {
    /// What you really said, when the server heard it better than the phone.
    case heard(String)
    /// More of the reply's text.
    case text(String)
    /// One sentence in Astra's voice (WAV).
    case audio(Data)
    /// Finished. `text` is the full reply (with "sir"/"ma'am" added where it belongs).
    case done(text: String, audioChunks: Int)
    /// Something went wrong; `message` is what Astra says about it.
    case failed(message: String, audioChunks: Int)
}

/// WebSocket link to astra-core (the brain on the home server). Reconnects
/// with backoff, and streams Gemini replies back for `ask(_:)`.
@MainActor
@Observable
final class ConnectionManager {
    enum Status: Equatable {
        case disconnected, connecting, connected

        var label: String {
            switch self {
            case .disconnected: "Brain offline"
            case .connecting: "Connecting"
            case .connected: "Brain online"
            }
        }
    }

    /// A failed `ask`. `spoken` is what Astra should say about it.
    struct BrainError: Error {
        let code: String
        let spoken: String

        static let offline = BrainError(code: "offline", spoken: "I can't reach my brain on the home server right now.")
        static let timeout = BrainError(code: "timeout", spoken: "My brain is taking too long to answer. Try again in a moment.")
    }

    private(set) var status: Status = .disconnected
    /// A short visit (talking from the Dynamic Island): the server keeps spoken
    /// reminders and timers for the phones that stay connected.
    var brief = false

    /// astra-core on the home server: over Tailscale, or
    /// directly on the server's own Wi-Fi (for phones without Tailscale).
    /// Tried in turn; the one that works is remembered.
    /// Override with launch arg `-AstraServerURL ws://host:port/ws`.
    private let serverURLs: [URL] = {
        if let custom = UserDefaults.standard.string(forKey: "AstraServerURL"), let url = URL(string: custom) {
            return [url]
        }
        return AstraConfig.serverHosts.compactMap { URL(string: "ws://\($0):8000/ws") }
    }()
    private var urlIndex = UserDefaults.standard.integer(forKey: "AstraServerURLIndex")
    var serverURL: URL { serverURLs[urlIndex % serverURLs.count] }

    private var task: URLSessionWebSocketTask?
    private var loop: Task<Void, Never>?
    private var retryDelay: Double = 2
    private var pending: [String: AsyncThrowingStream<BrainEvent, Error>.Continuation] = [:]
    private var lastEvent: [String: Date] = [:]
    /// A reminder came due on the server: its words and Astra's voice (if any).
    var onReminder: (@MainActor (String, Data?) -> Void)?
    /// The camera (HOME/AWAY) as the server last reported it.
    struct CameraState: Equatable {
        var mode = "home"
        var online = false
        var lastPerson: Date?
        var lastCat: Date?
        /// Tapo privacy mode: true = the camera can't see (HOME). nil = unknown.
        var privacy: Bool?
        var privacyError = ""
        /// Tapo's own lens-off mode is on too (only when its login works).
        var lensOff: Bool?
        /// The live view is open somewhere (privacy lifted for it).
        var live = false
        var isAway: Bool { mode == "away" }
    }

    /// Open (true) or close the live view. At HOME this lifts privacy mode
    /// until it's closed; the server puts it back on its own after 15 minutes.
    /// True while the live view is open on this phone; re-sent after a reconnect
    /// so a request made while the connection was down isn't lost.
    private(set) var wantsLive = false

    func setCameraLive(_ on: Bool) {
        wantsLive = on
        sendAny(["type": "camera_live", "on": on])
    }

    /// The live player page, relayed by astra-core (MSE: about half a second behind).
    var cameraLiveURL: URL? {
        guard var parts = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme == "wss" ? "https" : "http"
        parts.path = "/camera/live/stream.html"
        parts.queryItems = [URLQueryItem(name: "src", value: "room"), URLQueryItem(name: "mode", value: "mse")]
        return parts.url
    }
    private(set) var camera = CameraState()

    /// Upcoming events from Apple Calendar (read-only, via the server).
    struct CalendarEvent: Identifiable, Equatable {
        let id: String
        let title: String
        let start: Date
        let end: Date?
        let allDay: Bool
        let location: String
        let calendar: String

        var isOver: Bool { (end ?? start.addingTimeInterval(allDay ? 86_400 : 3_600)) < Date() }
    }
    private(set) var events: [CalendarEvent] = []

    /// Current weather from the server (Open-Meteo).
    struct WeatherNow: Equatable {
        var temp = 0, feels = 0, high = 0, low = 0, rain = 0
        var condition = "", symbol = "cloud.fill", place = ""
    }
    private(set) var weather: WeatherNow?

    /// Spotify on the display phone: what's playing and what's next.
    struct Song: Equatable {
        var uri = "", title = "", artist = "", album = "", art = ""
        var durationMs = 0
    }
    struct MusicState: Equatable {
        var signedIn = false, connected = false, playing = false, shuffle = false
        var track: Song?
        var queue: [Song] = []
        var device = "", error = ""
        var progressMs = 0
        /// When this phone got the progress above (it moves the bar on its own after that).
        var receivedAt = Date()

        func progress(at now: Date) -> Int {
            guard let track else { return 0 }
            let moved = playing ? Int(now.timeIntervalSince(receivedAt) * 1000) : 0
            return min(progressMs + moved, track.durationMs)
        }
    }
    private(set) var music = MusicState()

    /// A running countdown set by voice ("set a timer for 10 minutes").
    struct AstraTimer: Identifiable, Equatable {
        let id: String
        let label: String
        let ends: Date
    }
    private(set) var timers: [AstraTimer] = []
    func cancelTimer(_ timer: AstraTimer) { sendAny(["type": "timer_cancel", "label": timer.label]) }
    /// "Astra, turn it up": the display phone changes its own volume.
    private(set) var volumeRequest: (id: UUID, level: Double?, change: Double?)?

    func musicControl(_ action: String, index: Int? = nil, positionMs: Int? = nil) {
        var msg: [String: Any] = ["type": "music_control", "action": action]
        if let index { msg["index"] = index }
        if let positionMs { msg["position_ms"] = positionMs }
        // Feels instant; the server confirms a moment later.
        if action == "toggle" {
            music.progressMs = music.progress(at: Date())
            music.receivedAt = Date()
            music.playing.toggle()
        }
        music.error = ""
        sendAny(msg)
    }

    func refreshMusic() { sendAny(["type": "music_get"]) }

    /// What needs you: Instinct's daily to-do email first, then Astra's own picks.
    struct Todo: Identifiable, Equatable {
        let id: String
        let text: String
        let who: String
        let due: String
        let fromInstinct: Bool
        let received: Date
    }
    private(set) var todos: [Todo] = []

    /// Ticks one off (hidden in Astra on every phone; Gmail is untouched).
    func markTodoDone(_ id: String) {
        todos.removeAll { $0.id == id }
        sendAny(["type": "todo_done", "id": id])
    }
    /// The next event that hasn't finished (timed events before all-day ones).
    var upNext: CalendarEvent? {
        let live = events.filter { !$0.isOver }
        return live.first { !$0.allDay } ?? live.first
    }
    /// A person was seen while AWAY (the server also pushes to your phone).
    var onCameraAlert: (@MainActor (String) -> Void)?

    /// HOME (nobody watched) or AWAY (people alerts, cat clips).
    func setCameraMode(away: Bool) {
        camera.mode = away ? "away" : "home"   // feels instant; the server confirms
        sendAny(["type": "camera_mode", "mode": camera.mode])
    }

    /// A fresh still from the camera, through astra-core.
    var cameraFrameURL: URL? {
        guard var parts = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme == "wss" ? "https" : "http"
        parts.path = "/camera/frame.jpg"
        return parts.url
    }

    /// An ordinary web address on astra-core, over whichever connection is working.
    func astraURL(_ path: String) -> URL? {
        guard var parts = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme == "wss" ? "https" : "http"
        parts.path = path
        return parts.url
    }

    /// The real lights' state, whenever any phone (or a wall switch) changes it.
    var onLightsState: (@MainActor ([[String: Any]], String) -> Void)?

    /// Asks the server to change the lights (nil MACs = every bulb).
    func setLights(_ macs: [String]?, on: Bool?, hue: Double?, saturation: Double?, brightness: Double?) {
        var msg: [String: Any] = ["type": "lights"]
        if let macs { msg["bulbs"] = macs }
        if let on { msg["on"] = on }
        if let hue { msg["hue"] = hue }
        if let saturation { msg["saturation"] = saturation }
        if let brightness { msg["brightness"] = brightness }
        sendAny(msg)
    }

    /// Puts bulbs (nil = every one) on or off TV sync.
    func syncLights(_ macs: [String]?, on: Bool) {
        var msg: [String: Any] = ["type": "light_sync", "on": on]
        if let macs { msg["bulbs"] = macs }
        sendAny(msg)
    }

    /// Measurements of a loud sound, for tuning clap detection from the server log.
    func sendClapMeasure(peak: Float, rms: Float, duration: Double, crest: Float, clap: Bool) {
        sendAny(["type": "debug", "event": "sound", "peak": Double(peak), "rms": Double(rms),
                 "duration": duration, "crest": Double(crest), "clap": clap])
    }

    private func sendAny(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let json = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(json)) { _ in }
    }
    var isConnected: Bool { status == .connected && task != nil }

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

    /// Hangs up for good (until `connect()` is called again).
    func disconnect() {
        loop?.cancel()
        loop = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        status = .disconnected
    }

    /// Reconnect right away, e.g. when the app comes back to the foreground.
    func reconnectNow() {
        guard status != .connected else { return }
        retryDelay = 2
        loop?.cancel()
        loop = nil
        task?.cancel(with: .goingAway, reason: nil)
        connect()
    }

    /// Sends what you said (and a clip of your voice, so the brain knows who
    /// you are) to the brain; yields the reply as it streams in.
    func ask(_ text: String, voice: Data) -> AsyncThrowingStream<BrainEvent, Error> {
        request(type: "utterance", text: text, voice: voice)
    }

    /// The phone answered by itself (lights, time). The brain adds the right
    /// title and says it in Astra's voice.
    /// `heard` is what you said, so the brain's conversation includes it
    /// ("turn it back to cozy" right after "make the lights red").
    func speak(_ text: String, voice: Data, heard: String = "") -> AsyncThrowingStream<BrainEvent, Error> {
        request(type: "speak", text: text, voice: voice, heard: heard)
    }

    private func request(type: String, text: String, voice: Data, heard: String = "") -> AsyncThrowingStream<BrainEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<BrainEvent, Error>.makeStream()
        guard isConnected else {
            continuation.finish(throwing: BrainError.offline)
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
        var message = ["type": type, "id": id, "text": text]
        if !heard.isEmpty { message["heard"] = heard }
        if !voice.isEmpty { message["audio"] = voice.base64EncodedString() }
        send(message)

        // Give up if the brain goes quiet for too long.
        Task { [weak self] in
            while let self, let last = self.lastEvent[id] {
                if Date().timeIntervalSince(last) > 20 {
                    self.pending.removeValue(forKey: id)?.finish(throwing: BrainError.timeout)
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        return stream
    }

    private func send(_ message: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let json = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(json)) { _ in }
    }

    private func runSession() async {
        status = .connecting
        let index = urlIndex % serverURLs.count
        let task = URLSession.shared.webSocketTask(with: serverURLs[index])
        self.task = task
        task.resume()
        var connected = false
        // Don't hang on an address that isn't reachable from this network.
        let connectTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled, self?.status == .connecting { task.cancel(with: .goingAway, reason: nil) }
        }
        defer { connectTimer.cancel() }
        do {
            // The send only completes once the WebSocket handshake has, so this
            // proves the server is there.
            try await task.send(.string(#"{"type":"hello","client":"\#(Self.clientName)","brief":\#(brief)}"#))
            connected = true
            connectTimer.cancel()
            status = .connected
            retryDelay = 2
            urlIndex = index   // photos and live video use the address that answered
            UserDefaults.standard.set(index, forKey: "AstraServerURLIndex")
            sendAny(["type": "lights_get"])
            if wantsLive { sendAny(["type": "camera_live", "on": true]) }
            while !Task.isCancelled {
                let message = try await task.receive()
                switch message {
                case .string(let text): handle(Data(text.utf8))
                case .data(let data): handle(data)
                @unknown default: break
                }
            }
        } catch {
            // A cancelled, stale attempt must not touch a newer session's state.
            guard self.task === task else { task.cancel(with: .goingAway, reason: nil); return }
            status = .disconnected
            if !connected && serverURLs.count > 1 {
                // That address didn't answer: try the other one next, right away.
                urlIndex = (index + 1) % serverURLs.count
                retryDelay = min(retryDelay, 1)
            }
        }
        task.cancel(with: .goingAway, reason: nil)
        if self.task === task { self.task = nil }
        // Anything still waiting will never get an answer on this socket.
        for continuation in pending.values { continuation.finish(throwing: BrainError.offline) }
        pending.removeAll()
    }

    private func handle(_ data: Data) {
        guard let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String else { return }
        let id = msg["id"] as? String ?? ""
        if pending[id] != nil { lastEvent[id] = Date() }
        let chunks = msg["audio_chunks"] as? Int ?? 0
        switch type {
        case "heard":
            if let text = msg["text"] as? String { pending[id]?.yield(.heard(text)) }
        case "reply_delta":
            if let text = msg["text"] as? String { pending[id]?.yield(.text(text)) }
        case "reply_audio":
            if let b64 = msg["audio"] as? String, let wav = Data(base64Encoded: b64) {
                pending[id]?.yield(.audio(wav))
            }
        case "reply_done":
            let continuation = pending.removeValue(forKey: id)
            continuation?.yield(.done(text: msg["text"] as? String ?? "", audioChunks: chunks))
            continuation?.finish()
        case "welcome":
            if let words = msg["words"] as? [String] { SpeechWords.save(words) }
        case "camera_state":
            func date(_ key: String) -> Date? { (msg[key] as? Double).map { Date(timeIntervalSince1970: $0) } }
            camera = CameraState(mode: msg["mode"] as? String ?? "home", online: msg["online"] as? Bool ?? false,
                                 lastPerson: date("last_person"), lastCat: date("last_cat"),
                                 privacy: msg["privacy"] as? Bool, privacyError: msg["privacy_error"] as? String ?? "",
                                 lensOff: msg["lens_off"] as? Bool,
                                 live: msg["live"] as? Bool ?? false)
        case "weather_state":
            if let temp = msg["temp"] as? Int {
                weather = WeatherNow(temp: temp, feels: msg["feels"] as? Int ?? temp,
                                     high: msg["high"] as? Int ?? temp, low: msg["low"] as? Int ?? temp,
                                     rain: msg["rain"] as? Int ?? 0, condition: msg["condition"] as? String ?? "",
                                     symbol: msg["symbol"] as? String ?? "cloud.fill", place: msg["place"] as? String ?? "")
            }
        case "timers":
            let list = msg["items"] as? [[String: Any]] ?? []
            timers = list.compactMap { t in
                guard let id = t["id"] as? String, let ends = t["ends"] as? Double else { return nil }
                return AstraTimer(id: id, label: t["label"] as? String ?? "", ends: Date(timeIntervalSince1970: ends))
            }
        case "music_state":
            func song(_ d: Any?) -> Song? {
                guard let d = d as? [String: Any], let title = d["title"] as? String else { return nil }
                return Song(uri: d["uri"] as? String ?? "", title: title, artist: d["artist"] as? String ?? "",
                            album: d["album"] as? String ?? "", art: d["art"] as? String ?? "",
                            durationMs: d["duration_ms"] as? Int ?? 0)
            }
            music = MusicState(signedIn: msg["signed_in"] as? Bool ?? false,
                               connected: msg["connected"] as? Bool ?? false,
                               playing: msg["playing"] as? Bool ?? false,
                               shuffle: msg["shuffle"] as? Bool ?? false,
                               track: song(msg["track"]),
                               queue: (msg["queue"] as? [Any] ?? []).compactMap(song),
                               device: msg["device"] as? String ?? "", error: msg["error"] as? String ?? "",
                               progressMs: msg["progress_ms"] as? Int ?? 0, receivedAt: Date())
        case "music_volume":
            volumeRequest = (UUID(), (msg["level"] as? Double), (msg["change"] as? Double))
        case "calendar_state":
            let list = msg["events"] as? [[String: Any]] ?? []
            events = list.compactMap { e in
                guard let title = e["title"] as? String, let start = e["start"] as? Double else { return nil }
                return CalendarEvent(id: "\(title)-\(start)", title: title, start: Date(timeIntervalSince1970: start),
                                     end: (e["end"] as? Double).map { Date(timeIntervalSince1970: $0) },
                                     allDay: e["all_day"] as? Bool ?? false, location: e["location"] as? String ?? "",
                                     calendar: e["calendar"] as? String ?? "")
            }
        case "priorities_state":
            let list = msg["todos"] as? [[String: Any]] ?? []
            todos = list.compactMap { t in
                guard let id = t["id"] as? String, let text = t["text"] as? String else { return nil }
                return Todo(id: id, text: text, who: t["who"] as? String ?? "", due: t["due"] as? String ?? "",
                            fromInstinct: (t["source"] as? String) == "instinct",
                            received: Date(timeIntervalSince1970: t["received"] as? Double ?? 0))
            }
        case "camera_alert":
            if let text = msg["text"] as? String { onCameraAlert?(text) }
        case "lights_state":
            if let bulbs = msg["bulbs"] as? [[String: Any]] { onLightsState?(bulbs, msg["sync"] as? String ?? "off") }
        case "reminder":
            if let text = msg["text"] as? String {
                let wav = (msg["audio"] as? String).flatMap { Data(base64Encoded: $0) }
                onReminder?(text, wav)
            }
        case "reply_error":
            let continuation = pending.removeValue(forKey: id)
            continuation?.yield(.failed(message: msg["message"] as? String ?? BrainError.offline.spoken, audioChunks: chunks))
            continuation?.finish()
        default:
            break
        }
    }

    /// Lets the server tell the two phones apart in its logs.
    private static let clientName: String = {
        #if targetEnvironment(simulator)
        return "astra-display simulator"
        #else
        // A short random tag per install, e.g. "astra-display 3fa9".
        let key = "AstraClientTag"
        let tag = UserDefaults.standard.string(forKey: key) ?? {
            let new = String(UUID().uuidString.prefix(4)).lowercased()
            UserDefaults.standard.set(new, forKey: key)
            return new
        }()
        return "astra-display \(tag)"
        #endif
    }()
}
