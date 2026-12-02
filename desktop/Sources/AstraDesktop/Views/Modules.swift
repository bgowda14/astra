import SwiftUI
import WebKit

// MARK: Lights

struct LightsModule: View {
    let lights: LightsStore
    let model: AppModel

    private let swatches: [(Double, Double)] = [
        (0.07, 0.80), (0.12, 0.05), (0.0, 0.85), (0.92, 0.7), (0.78, 0.75), (0.62, 0.8), (0.52, 0.7), (0.33, 0.7),
    ]

    var body: some View {
        HUDCard("Lights", symbol: "lightbulb.2.fill") {
            Button { lights.setAll(!lights.anyOn) } label: {
                Image(systemName: "power").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(lights.anyOn ? HUD.cyan : HUD.faint)
            }
            .buttonStyle(.plain).help(lights.anyOn ? "All off" : "All on")
        } content: {
            HStack(spacing: 10) {
                ForEach(Array(lights.bulbs.enumerated()), id: \.element.id) { index, bulb in
                    BulbTile(bulb: bulb, selected: !lights.linked && lights.selected == index) {
                        lights.toggle(index)
                    } select: {
                        lights.selected = index
                        lights.linked = false
                    }
                }
            }
            HStack {
                Text(lights.linked ? "ALL BULBS" : lights.active.name.uppercased()).hudLabel(8.5, color: HUD.dim)
                Spacer()
                Button { lights.linked.toggle() } label: {
                    Label(lights.linked ? "LINKED" : "SINGLE", systemImage: lights.linked ? "link" : "link.badge.plus")
                        .font(HUD.label(8.5)).foregroundStyle(HUD.cyan)
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 10) {
                Image(systemName: "sun.min").font(.system(size: 11)).foregroundStyle(HUD.dim)
                HUDSlider(value: Binding(get: { lights.active.brightness }, set: { lights.setBrightness($0) }),
                          tint: lights.active.color)
                Text("\(Int(lights.active.brightness * 100))%").font(HUD.mono(10)).foregroundStyle(HUD.dim)
                    .frame(width: 34, alignment: .trailing)
            }
            HStack(spacing: 7) {
                ForEach(Array(swatches.enumerated()), id: \.offset) { _, s in
                    let color = Color(hue: s.0, saturation: s.1, brightness: 1)
                    let current = abs(lights.active.hue - s.0) < 0.01 && abs(lights.active.saturation - s.1) < 0.02
                    Circle().fill(color)
                        .frame(width: 22, height: 22)
                        .overlay(Circle().strokeBorder(.white.opacity(current ? 0.9 : 0.15), lineWidth: current ? 2 : 1))
                        .shadow(color: color.opacity(current ? 0.8 : 0.3), radius: current ? 7 : 3)
                        .onTapGesture { lights.setColor(hue: s.0, saturation: s.1) }
                }
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
                ForEach(LightMood.allCases) { mood in
                    HUDChip(text: mood.rawValue, symbol: mood.symbol) { lights.apply(mood) }
                }
            }
            HUDChip(text: "Sync with TV", symbol: "tv.and.mediabox", tint: HUD.amber) {
                model.session.send("Sync the lights with the TV")
            }
        }
    }
}

private struct BulbTile: View {
    let bulb: Bulb
    let selected: Bool
    let toggle: () -> Void
    let select: () -> Void

    var body: some View {
        let glow = bulb.isOn ? bulb.color : Color.white.opacity(0.2)
        VStack(spacing: 8) {
            ZStack {
                Circle().fill(glow.opacity(bulb.isOn ? 0.25 * max(0.3, bulb.brightness) + 0.1 : 0.05)).frame(width: 44, height: 44)
                    .blur(radius: bulb.isOn ? 6 : 0)
                Image(systemName: bulb.isOn ? "lightbulb.max.fill" : "lightbulb")
                    .font(.system(size: 20))
                    .foregroundStyle(glow)
                    .shadow(color: bulb.isOn ? glow : .clear, radius: 6)
            }
            Text(bulb.name.uppercased()).hudLabel(8, color: HUD.dim, tracking: 1).lineLimit(1)
            Text(!bulb.reachable ? "NO SIGNAL" : bulb.isOn ? "\(Int(bulb.brightness * 100))%" : "OFF")
                .font(HUD.mono(9)).foregroundStyle(bulb.reachable ? HUD.faint : HUD.red)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(glow.opacity(bulb.isOn ? 0.06 : 0.02)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? HUD.cyan.opacity(0.7) : glow.opacity(0.18)))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: select)
        .onTapGesture(perform: toggle)
        .help("Click to switch, double-click to adjust on its own")
    }
}

// MARK: Music

struct MusicModule: View {
    let connection: Connection

    var body: some View {
        let music = connection.music
        HUDCard("Music", symbol: "waveform") {
            if !music.device.isEmpty { Text(music.device.uppercased()).hudLabel(8, color: HUD.faint, tracking: 1).lineLimit(1) }
        } content: {
            if !music.signedIn {
                Text("Spotify isn't connected yet. Sign in on the server's /spotify page.")
                    .font(.system(size: 12)).foregroundStyle(HUD.dim)
            } else if let track = music.track {
                HStack(spacing: 12) {
                    AsyncImage(url: URL(string: track.art)) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "music.note").foregroundStyle(HUD.cyan).frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(HUD.cyan.opacity(0.08))
                    }
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(HUD.cyan.opacity(0.25)))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(HUD.text).lineLimit(1)
                        Text(track.artist).font(.system(size: 11.5)).foregroundStyle(HUD.dim).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    let done = Double(music.progress(at: timeline.date))
                    let total = Double(max(track.durationMs, 1))
                    VStack(spacing: 4) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.08))
                                Capsule().fill(HUD.cyan).frame(width: geo.size.width * min(1, done / total))
                                    .shadow(color: HUD.cyan, radius: 4)
                            }
                        }
                        .frame(height: 3)
                        HStack {
                            Text(clock(done)).font(HUD.mono(9)).foregroundStyle(HUD.faint)
                            Spacer()
                            Text(clock(total)).font(HUD.mono(9)).foregroundStyle(HUD.faint)
                        }
                    }
                }
            } else {
                Text("Nothing playing.").font(.system(size: 12)).foregroundStyle(HUD.dim)
            }
            if music.signedIn {
                HStack(spacing: 10) {
                    Spacer()
                    HUDButton(symbol: "backward.fill") { connection.musicControl("previous") }
                    HUDButton(symbol: music.playing ? "pause.fill" : "play.fill", active: music.playing, size: 46) {
                        connection.musicControl("toggle")
                    }
                    HUDButton(symbol: "forward.fill") { connection.musicControl("next") }
                    Spacer()
                }
            }
            if !music.error.isEmpty {
                Text(music.error).font(.system(size: 11)).foregroundStyle(HUD.amber)
            }
        }
    }

    private func clock(_ ms: Double) -> String {
        let s = Int(ms / 1000)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: TV

struct TVModule: View {
    let model: AppModel

    var body: some View {
        let tv = model.tv
        HUDCard("Television", symbol: "tv") {
            HStack(spacing: 5) {
                Circle().fill(tv.on ? HUD.green : (tv.reachable ? HUD.faint : HUD.red)).frame(width: 5, height: 5)
                Text(tv.on ? "ON" : (tv.reachable ? "STANDBY" : "NO LINK")).hudLabel(8, color: HUD.dim, tracking: 1)
            }
        } content: {
            if tv.on, !(tv.app.isEmpty && tv.playing.isEmpty) {
                VStack(alignment: .leading, spacing: 2) {
                    if !tv.app.isEmpty { Text(tv.app.uppercased()).hudLabel(8.5, color: HUD.cyan, tracking: 1.4) }
                    if !tv.playing.isEmpty {
                        Text(tv.playing).font(.system(size: 12.5, weight: .medium)).foregroundStyle(HUD.text).lineLimit(2)
                    }
                }
            }
            HStack(alignment: .center, spacing: 16) {
                DPad(model: model)
                VStack(spacing: 8) {
                    HUDButton(symbol: "power", tint: tv.on ? HUD.green : HUD.red, size: 36) { model.tvPower(!tv.on) }
                    HUDButton(symbol: "speaker.plus.fill", size: 36) { model.tvVolume("up") }
                    Text(tv.volume.map { "\($0)" } ?? "—").font(HUD.mono(11)).foregroundStyle(HUD.dim)
                    HUDButton(symbol: "speaker.minus.fill", size: 36) { model.tvVolume("down") }
                    HUDButton(symbol: tv.muted ? "speaker.slash.fill" : "speaker.fill", tint: tv.muted ? HUD.amber : HUD.cyan,
                              active: tv.muted, size: 36) { model.tvVolume(tv.muted ? "unmute" : "mute") }
                }
            }
            HStack(spacing: 8) {
                HUDButton(symbol: "arrow.uturn.backward", label: "Back", size: 34) { model.tvKey("back") }
                HUDButton(symbol: "house.fill", label: "Home", size: 34) { model.tvKey("home") }
                HUDButton(symbol: "backward.fill", size: 34) { model.tvKey("rewind") }
                HUDButton(symbol: "playpause.fill", size: 34) { model.tvKey("play") }
                HUDButton(symbol: "forward.fill", size: 34) { model.tvKey("fast_forward") }
            }
            if !model.tvMessage.isEmpty {
                Text(model.tvMessage).font(.system(size: 11)).foregroundStyle(HUD.amber)
            }
        }
    }
}

private struct DPad: View {
    let model: AppModel

    var body: some View {
        ZStack {
            Circle().fill(HUD.cyan.opacity(0.05)).overlay(Circle().strokeBorder(HUD.cyan.opacity(0.22)))
            Circle().strokeBorder(HUD.cyan.opacity(0.1), style: StrokeStyle(lineWidth: 1, dash: [2, 4])).padding(14)
            arrow("chevron.up", "up").offset(y: -58)
            arrow("chevron.down", "down").offset(y: 58)
            arrow("chevron.left", "left").offset(x: -58)
            arrow("chevron.right", "right").offset(x: 58)
            Button { model.tvKey("ok") } label: {
                Text("OK").font(HUD.label(12)).tracking(2).foregroundStyle(HUD.base)
                    .frame(width: 58, height: 58)
                    .background(Circle().fill(HUD.cyan))
                    .shadow(color: HUD.cyan.opacity(0.7), radius: 10)
            }
            .buttonStyle(.plain)
        }
        .frame(width: 168, height: 168)
    }

    private func arrow(_ symbol: String, _ key: String) -> some View {
        Button { model.tvKey(key) } label: {
            Image(systemName: symbol).font(.system(size: 16, weight: .bold)).foregroundStyle(HUD.cyan)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: Camera

struct CameraModule: View {
    let model: AppModel
    @State private var showLive = false

    var body: some View {
        let camera = model.connection.camera
        HUDCard("Room camera", symbol: "video.fill") {
            HStack(spacing: 5) {
                Circle().fill(camera.online ? HUD.green : HUD.red).frame(width: 5, height: 5)
                Text(camera.online ? "ONLINE" : "OFFLINE").hudLabel(8, color: HUD.dim, tracking: 1)
            }
        } content: {
            HStack(spacing: 8) {
                HUDChip(text: "Home", symbol: "house.fill", active: !camera.isAway) { model.connection.setCameraMode(away: false) }
                HUDChip(text: "Away", symbol: "shield.lefthalf.filled", tint: HUD.amber, active: camera.isAway) {
                    model.connection.setCameraMode(away: true)
                }
                Spacer()
                if camera.privacy == false {
                    HUDChip(text: "Live", symbol: "dot.radiowaves.left.and.right", tint: HUD.red) { showLive = true }
                }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.5))
                if camera.privacy != false {
                    VStack(spacing: 6) {
                        Image(systemName: "eye.slash.fill").font(.system(size: 22)).foregroundStyle(HUD.cyan.opacity(0.7))
                        Text("PRIVACY MODE").hudLabel(9, color: HUD.cyan.opacity(0.8))
                        Text("Live view is off for privacy.").font(.system(size: 10.5)).foregroundStyle(HUD.faint)
                    }
                } else if let frame = model.cameraFrame {
                    Image(nsImage: frame).resizable().scaledToFill()
                } else {
                    ProgressView().controlSize(.small)
                }
                CornerBrackets(length: 10).stroke(HUD.cyan.opacity(0.6), lineWidth: 1).padding(6)
            }
            .frame(height: 170)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                if let seen = camera.lastPerson { lastSeen("PERSON", seen) }
                Spacer()
                if let seen = camera.lastCat { lastSeen("CAT", seen) }
            }
        }
        .sheet(isPresented: $showLive) { LiveCameraSheet(model: model) }
    }

    private func lastSeen(_ what: String, _ date: Date) -> some View {
        HStack(spacing: 4) {
            Text(what).hudLabel(8, color: HUD.faint, tracking: 1)
            Text(date, style: .relative).font(HUD.mono(9)).foregroundStyle(HUD.dim)
        }
    }
}

private struct LiveCameraSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Circle().fill(HUD.red).frame(width: 7, height: 7).shadow(color: HUD.red, radius: 4)
                Text("LIVE · ROOM CAMERA").hudLabel(10, color: HUD.text)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            if let url = model.cameraLiveURL {
                WebView(url: url).frame(minWidth: 860, minHeight: 500)
            }
        }
        .background(HUD.base)
        .onAppear { model.connection.setCameraLive(true) }
        .onDisappear { model.connection.setCameraLive(false) }
    }
}

private struct WebView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}
}

// MARK: Day

struct DayModule: View {
    let connection: Connection

    var body: some View {
        HUDCard("Today", symbol: "calendar") {
            EmptyView()
        } content: {
            let events = connection.events.filter { !$0.isOver }
            if !connection.timers.isEmpty {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    VStack(spacing: 6) {
                        ForEach(connection.timers) { timer in
                            HStack {
                                Image(systemName: "timer").foregroundStyle(HUD.amber).font(.system(size: 11))
                                Text(timer.label.capitalized).font(.system(size: 12)).foregroundStyle(HUD.text)
                                Spacer()
                                Text(countdown(timer.ends.timeIntervalSince(timeline.date)))
                                    .font(HUD.mono(13, .light)).foregroundStyle(HUD.amber).monospacedDigit()
                                Button { connection.cancelTimer(timer) } label: {
                                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(HUD.faint)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            if events.isEmpty && connection.todos.isEmpty && connection.timers.isEmpty {
                Text("Nothing scheduled. A clear day.").font(.system(size: 12)).foregroundStyle(HUD.dim)
            }
            ForEach(events.prefix(5)) { event in
                HStack(alignment: .top, spacing: 10) {
                    Text(event.allDay ? "ALL DAY" : event.start.formatted(.dateTime.hour().minute()))
                        .font(HUD.mono(10)).foregroundStyle(HUD.cyan).frame(width: 58, alignment: .leading)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(event.title).font(.system(size: 12.5)).foregroundStyle(HUD.text).lineLimit(1)
                        if !event.location.isEmpty {
                            Text(event.location).font(.system(size: 10.5)).foregroundStyle(HUD.faint).lineLimit(1)
                        }
                    }
                }
            }
            if !connection.todos.isEmpty {
                Text("PRIORITIES").hudLabel(8, color: HUD.faint).padding(.top, 2)
                ForEach(connection.todos.prefix(6)) { todo in
                    HStack(spacing: 9) {
                        Button { connection.markTodoDone(todo.id) } label: {
                            Image(systemName: "circle").font(.system(size: 12)).foregroundStyle(HUD.cyan)
                        }
                        .buttonStyle(.plain).help("Done")
                        Text(todo.text).font(.system(size: 12.5)).foregroundStyle(HUD.text).lineLimit(2)
                        Spacer()
                        if !todo.due.isEmpty { Text(todo.due.uppercased()).hudLabel(8, color: HUD.amber, tracking: 1) }
                    }
                }
            }
        }
    }

    private func countdown(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }
}
