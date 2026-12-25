import SwiftUI

struct Bulb: Identifiable, Equatable {
    let id: Int
    var name: String
    /// The real bulb this is (from the server); nil until the server reports in.
    var mac: String?
    var reachable = true
    var isOn = true
    /// Following the colours of the YouTube video on the TV.
    var syncing = false
    var hue = 0.08
    var saturation = 0.7
    var brightness = 0.8

    /// Lit right now, by itself or by the TV.
    var lit: Bool { isOn || syncing }
    var color: Color { Color(hue: hue, saturation: saturation, brightness: 1) }
}

enum LightMood: String, CaseIterable, Identifiable {
    case cozy = "Cozy", movie = "Movie", focus = "Focus", daylight = "Daylight"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .cozy: "flame.fill"
        case .movie: "film.fill"
        case .focus: "brain.head.profile"
        case .daylight: "sun.max.fill"
        }
    }
    /// hue, saturation, brightness
    var values: (Double, Double, Double) {
        switch self {
        case .cozy: (0.07, 0.80, 0.45)
        case .movie: (0.72, 0.75, 0.20)
        case .focus: (0.58, 0.12, 1.00)
        case .daylight: (0.12, 0.05, 0.90)
        }
    }
}

/// The WiZ bulbs as the phone sees them. Every change is sent to astra-core,
/// which drives the real bulbs over the home network and reports their state
/// back to every phone.
@MainActor
@Observable
final class LightsStore {
    /// Sends a change to the server: (bulb MACs or nil = all, on, hue, saturation, brightness).
    var send: (([String]?, Bool?, Double?, Double?, Double?) -> Void)?
    /// Puts bulbs on or off TV sync: (bulb MACs or nil = all, on).
    var sendSync: (([String]?, Bool) -> Void)?
    /// How the TV sync is going, from the server: "off", "following", "waiting" or "no tv".
    private(set) var syncStatus = "off"
    private var lastLocalChange = Date.distantPast
    private var throttled: Task<Void, Never>?
    private var queued: (Bool?, Double?, Double?, Double?)?

    /// The names are kept, so "turn on Fado" is understood before the server reports in.
    private static let namesKey = "AstraBulbNames"
    var bulbs: [Bulb] = (UserDefaults.standard.stringArray(forKey: namesKey) ?? ["Bulb 1", "Bulb 2"])
        .enumerated().map { Bulb(id: $0.offset, name: $0.element) }
    /// When linked, the wheel, brightness and moods drive every bulb at once.
    var linked = true
    var selected = 0

    var active: Bulb { bulbs[selected] }
    var anyOn: Bool { bulbs.contains(where: \.lit) }
    var allSyncing: Bool { bulbs.allSatisfy(\.syncing) }
    var anySyncing: Bool { bulbs.contains(where: \.syncing) }

    /// The bulbs the wheel, brightness and moods change. With one bulb on TV
    /// sync and one not, "both" means the free one, so the sync isn't broken.
    private var targets: [Int] {
        guard linked else { return [selected] }
        let free = bulbs.indices.filter { !bulbs[$0].syncing }
        return free.isEmpty ? Array(bulbs.indices) : free
    }

    /// MACs to address: nil means every bulb.
    private func macs(_ indices: [Int]) -> [String]? {
        if indices.count == bulbs.count { return nil }
        return indices.compactMap { bulbs.indices.contains($0) ? bulbs[$0].mac : nil }
    }

    func setColor(hue: Double, saturation: Double) {
        for i in targets {
            bulbs[i].hue = hue
            bulbs[i].saturation = saturation
            bulbs[i].isOn = true
            bulbs[i].syncing = false
        }
        push(on: nil, hue: hue, saturation: saturation, brightness: nil, throttle: true)
    }

    func setBrightness(_ value: Double) {
        for i in targets {
            bulbs[i].brightness = value
            bulbs[i].isOn = true
            bulbs[i].syncing = false
        }
        push(on: nil, hue: nil, saturation: nil, brightness: value, throttle: true)
    }

    func toggle(_ index: Int) {
        bulbs[index].isOn = !bulbs[index].lit
        bulbs[index].syncing = false
        lastLocalChange = Date()
        send?(macs([index]), bulbs[index].isOn, nil, nil, nil)
    }

    func setAll(_ on: Bool) {
        for i in bulbs.indices {
            bulbs[i].isOn = on
            bulbs[i].syncing = false
        }
        lastLocalChange = Date()
        send?(nil, on, nil, nil, nil)
    }

    /// One bulb (or, with nil, all of them) follows the TV or stops doing so.
    /// The server answers with the real state, so nothing is held back here.
    func setSync(_ index: Int?, _ on: Bool) {
        let which = index.map { [$0] } ?? Array(bulbs.indices)
        guard index == nil || bulbs[which[0]].mac != nil else { return }
        for i in which { bulbs[i].syncing = on }
        lastLocalChange = .distantPast
        sendSync?(index == nil ? nil : which.compactMap { bulbs[$0].mac }, on)
    }

    func apply(_ mood: LightMood) {
        let (h, s, b) = mood.values
        for i in targets {
            bulbs[i].hue = h
            bulbs[i].saturation = s
            bulbs[i].brightness = b
            bulbs[i].isOn = true
            bulbs[i].syncing = false
        }
        push(on: true, hue: h, saturation: s, brightness: b, throttle: false)
    }

    /// Sends a change; wheel and slider drags are throttled to ~8 a second,
    /// always ending on the latest value.
    private func push(on: Bool?, hue: Double?, saturation: Double?, brightness: Double?, throttle: Bool) {
        lastLocalChange = Date()
        let targets = macs(self.targets)
        guard throttle else {
            send?(targets, on, hue, saturation, brightness)
            return
        }
        queued = (on, hue ?? queued?.1, saturation ?? queued?.2, brightness ?? queued?.3)
        guard throttled == nil else { return }
        throttled = Task { [weak self] in
            while let self, let q = self.queued {
                self.queued = nil
                self.send?(targets, q.0, q.1, q.2, q.3)
                try? await Task.sleep(for: .milliseconds(120))
            }
            self?.throttled = nil
        }
    }

    /// The real bulbs, as reported by the server. Ignored for a moment after
    /// a local change, so a drag in progress isn't yanked back.
    func update(fromServer list: [[String: Any]], sync: String = "off") {
        syncStatus = sync
        guard Date().timeIntervalSince(lastLocalChange) > 1.0, !list.isEmpty else { return }
        bulbs = list.enumerated().map { i, d in
            Bulb(id: i, name: d["name"] as? String ?? "Bulb \(i + 1)", mac: d["mac"] as? String,
                 reachable: d["reachable"] as? Bool ?? false, isOn: d["on"] as? Bool ?? false,
                 syncing: d["sync"] as? Bool ?? false,
                 hue: d["hue"] as? Double ?? 0.08, saturation: d["saturation"] as? Double ?? 0.7,
                 brightness: d["brightness"] as? Double ?? 0.8)
        }
        UserDefaults.standard.set(bulbs.map(\.name), forKey: Self.namesKey)
        if !bulbs.indices.contains(selected) { selected = 0 }
    }
}
