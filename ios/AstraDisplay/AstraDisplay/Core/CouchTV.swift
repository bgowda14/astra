import Foundation

/// The living-room TV. The full remote is a web page served by the Couch TV
/// bridge on the home laptop; the quick buttons beside it go through astra-core.
enum CouchTV {
    /// Every address of the remote page, best first: the home Wi-Fi, Tailscale,
    /// then the laptop's own "Astra Home" Wi-Fi. `patience` = seconds to answer.
    static let addresses: [(url: URL, patience: TimeInterval)] = [
        (AstraConfig.lanHost, 1.5),
        (AstraConfig.serverHost, 3.5),
        (AstraConfig.homeHost, 3.5),
    ].compactMap { (host: String?, patience: TimeInterval) in
        host.flatMap { URL(string: "http://\($0):5400") }.map { ($0, patience) }
    }

    /// The best address where the bridge answers (all are tried at once).
    static func findRemote() async -> URL? {
        await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, address) in addresses.enumerated() {
                group.addTask { (index, await isBridge(address.url, patience: address.patience)) }
            }
            var answers: [Int: Bool] = [:]
            for await (index, works) in group {
                answers[index] = works
                // Take the first working one, once everything better has said no.
                for i in addresses.indices {
                    guard let answer = answers[i] else { break }
                    if answer {
                        group.cancelAll()
                        return addresses[i].url
                    }
                }
            }
            return nil
        }
    }

    /// On someone else's network that address is a stranger's device, so check
    /// that what answers really is the bridge before showing its page.
    private static func isBridge(_ base: URL, patience: TimeInterval) async -> Bool {
        let request = URLRequest(url: base.appending(path: "api/health"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patience)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["ok"] as? Bool == true && json["tv_connected"] != nil
    }

    enum Button: CaseIterable, Identifiable {
        case power, mute, volumeDown, volumeUp, play, pause

        var id: Self { self }

        var symbol: String {
            switch self {
            case .power: "power"
            case .volumeUp: "speaker.plus.fill"
            case .volumeDown: "speaker.minus.fill"
            case .mute: "speaker.slash.fill"
            case .play: "play.fill"
            case .pause: "pause.fill"
            }
        }

        var label: String {
            switch self {
            case .power: "TV power"
            case .volumeUp: "TV volume up"
            case .volumeDown: "TV volume down"
            case .mute: "Mute the TV"
            case .play: "Play"
            case .pause: "Pause"
            }
        }
    }

    private static let offline = "Astra can't be reached right now."

    /// One request to astra-core's TV addresses. Returns what went wrong, if
    /// anything, and the reply.
    @MainActor
    private static func call(_ path: String, _ body: [String: Any]? = nil, patience: TimeInterval = 45,
                             astra: (String) -> URL?) async -> (problem: String?, reply: [String: Any]) {
        guard let url = astra(path) else { return (offline, [:]) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patience)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (offline, [:]) }
        return (reply["ok"] as? Bool == true ? nil : reply["error"] as? String ?? offline, reply)
    }

    /// Presses one remote button (up, ok, next, ...). Returns what went wrong, if anything.
    @MainActor
    static func key(_ name: String, astra: (String) -> URL?) async -> String? {
        await call("/tv/key", ["key": name], patience: 12, astra: astra).problem
    }

    /// Presses a quick button through astra-core. Returns what went wrong, if anything.
    /// (Waking the TV can take half a minute.)
    @MainActor
    static func press(_ button: Button, astra: (String) -> URL?) async -> String? {
        switch button {
        case .volumeUp:
            return await call("/tv/volume", ["action": "up", "steps": 2], astra: astra).problem
        case .volumeDown:
            return await call("/tv/volume", ["action": "down", "steps": 2], astra: astra).problem
        case .play:
            return await key("play", astra: astra)
        case .pause:
            return await key("pause", astra: astra)
        case .mute, .power:
            // Both flip, so ask the TV where it stands first.
            let status = await call("/tv/status", astra: astra)
            if let failed = status.problem { return failed }
            if button == .mute {
                let muted = status.reply["muted"] as? Bool == true
                return await call("/tv/volume", ["action": muted ? "unmute" : "mute"], astra: astra).problem
            }
            let on = status.reply["on"] as? Bool == true
            return await call("/tv/power", ["state": on ? "off" : "on"], astra: astra).problem
        }
    }
}
