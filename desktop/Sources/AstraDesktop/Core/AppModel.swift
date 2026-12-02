import AppKit
import Observation

/// Everything the windows show: the live link, the lights, the talk session,
/// the server's health and the TV.
@MainActor
@Observable
final class AppModel {
    let connection = Connection()
    let lights = LightsStore()
    let session: AstraSession

    struct Health: Equatable {
        var version = "", model = "", voice = ""
        var uptime = 0, clients = 0, memories = 0, conversations = 0
    }
    private(set) var health: Health?

    struct TVState: Equatable {
        var reachable = false, on = false, muted = false
        var app = "", playing = ""
        var volume: Int?
    }
    private(set) var tv = TVState()
    private(set) var tvMessage = ""

    /// A still from the room camera, refreshed while the Command Center is open.
    private(set) var cameraFrame: NSImage?
    var commandCenterOpen = false { didSet { if commandCenterOpen { pollNow() } } }

    var launchAtLogin = LoginItem.isOn {
        didSet { if launchAtLogin != LoginItem.isOn { LoginItem.set(launchAtLogin) } }
    }

    private var pollers: [Task<Void, Never>] = []

    init() {
        session = AstraSession(connection: connection, lights: lights)
        lights.send = { [weak connection] macs, on, hue, saturation, brightness in
            connection?.setLights(macs, on: on, hue: hue, saturation: saturation, brightness: brightness)
        }
        connection.onLightsState = { [weak lights] list in lights?.update(fromServer: list) }
        connection.onCameraAlert = { text in Notifier.post(title: "Astra camera", body: text) }
    }

    func start() {
        connection.connect()
        pollers = [
            every(seconds: 20) { await $0.loadHealth() },
            every(seconds: 8) { if $0.commandCenterOpen { await $0.loadTV() } },
            every(seconds: 4) { if $0.commandCenterOpen { await $0.loadFrame() } },
        ]
    }

    private func every(seconds: Double, _ work: @escaping @MainActor (AppModel) async -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await work(self)
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    private func pollNow() {
        Task { await loadHealth(); await loadTV(); await loadFrame() }
        connection.refresh()
    }

    // MARK: Server

    private func get(_ path: String) async -> [String: Any]? {
        guard let url = AstraSettings.http(path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    @discardableResult
    private func post(_ path: String, _ body: [String: Any]) async -> [String: Any]? {
        guard let url = AstraSettings.http(path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            return ["ok": false, "error": "Astra can't be reached."]
        }
        var json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if (response as? HTTPURLResponse)?.statusCode ?? 500 >= 400, json["error"] == nil {
            json["error"] = "The TV didn't answer."
        }
        return json
    }

    func loadHealth() async {
        guard let json = await get("/health") else { health = nil; return }
        let brain = json["brain"] as? [String: Any] ?? [:]
        let voice = json["voice"] as? [String: Any] ?? [:]
        let memory = json["memory"] as? [String: Any] ?? [:]
        health = Health(version: json["version"] as? String ?? "",
                        model: brain["last_used"] as? String ?? brain["model"] as? String ?? "",
                        voice: voice["main"] as? String ?? "",
                        uptime: json["uptime_s"] as? Int ?? 0,
                        clients: json["clients"] as? Int ?? 0,
                        memories: memory["memories"] as? Int ?? 0,
                        conversations: memory["conversations"] as? Int ?? 0)
    }

    // MARK: TV

    func loadTV() async {
        guard let json = await get("/tv/status") else { tv.reachable = false; return }
        guard json["ok"] as? Bool == true else {
            tv = TVState()
            tvMessage = json["error"] as? String ?? ""
            return
        }
        tv = TVState(reachable: true, on: json["on"] as? Bool ?? false, muted: json["muted"] as? Bool ?? false,
                     app: json["app"] as? String ?? "", playing: json["playing"] as? String ?? "",
                     volume: json["volume"] as? Int)
        tvMessage = ""
    }

    func tvKey(_ key: String) { tvSend("/tv/key", ["key": key]) }
    func tvVolume(_ action: String) { tvSend("/tv/volume", ["action": action, "steps": 2]) }
    func tvPower(_ on: Bool) { tvSend("/tv/power", ["state": on ? "on" : "off"]) }

    private func tvSend(_ path: String, _ body: [String: Any]) {
        Task {
            let reply = await post(path, body)
            tvMessage = reply?["error"] as? String ?? ""
            if let volume = reply?["volume"] as? Int { tv.volume = volume }
            try? await Task.sleep(for: .milliseconds(700))
            await loadTV()
        }
    }

    // MARK: Camera

    var cameraLiveURL: URL? { AstraSettings.http("/camera/live/stream.html?src=room&mode=mse") }

    func loadFrame() async {
        guard connection.camera.privacy == false, let url = AstraSettings.http("/camera/frame.jpg") else {
            cameraFrame = nil
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let (data, response) = try? await URLSession.shared.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200, let image = NSImage(data: data) {
            cameraFrame = image
        }
    }
}
