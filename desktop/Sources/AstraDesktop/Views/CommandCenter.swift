import SwiftUI

/// The full window (⌥⇧Space): the house at a glance and in reach.
struct CommandCenterView: View {
    let model: AppModel

    var body: some View {
        ZStack {
            HUDBackground()
            VStack(spacing: 0) {
                TopBar(model: model)
                HStack(alignment: .top, spacing: 18) {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 18) {
                            LightsModule(lights: model.lights, model: model)
                            MusicModule(connection: model.connection)
                        }
                        .padding(.bottom, 8)
                    }
                    .frame(width: 330)

                    CenterStage(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 18) {
                            TVModule(model: model)
                            CameraModule(model: model)
                            DayModule(connection: model.connection)
                        }
                        .padding(.bottom, 8)
                    }
                    .frame(width: 350)
                }
                .padding(.horizontal, 22)
                .padding(.top, 6)
                StatusStrip(model: model)
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 1180, minHeight: 760)
    }
}

// MARK: Top bar

private struct TopBar: View {
    let model: AppModel

    var body: some View {
        let connection = model.connection
        HStack(spacing: 18) {
            Color.clear.frame(width: 62, height: 1)   // the window buttons sit here
            ReactorCore(stage: model.session.stage, level: model.session.level, online: connection.isConnected,
                        compact: true)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("ASTRA").font(.system(size: 17, weight: .light, design: .monospaced)).tracking(6)
                    .foregroundStyle(HUD.ice)
                Text("COMMAND CENTER").hudLabel(8.5, color: HUD.cyan.opacity(0.7), tracking: 3)
            }
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                VStack(spacing: 0) {
                    Text(timeline.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
                        .font(.system(size: 26, weight: .ultraLight, design: .monospaced))
                        .foregroundStyle(HUD.ice)
                        .monospacedDigit()
                    Text(timeline.date.formatted(.dateTime.weekday(.wide).day().month(.wide)).uppercased())
                        .hudLabel(8.5, color: HUD.dim, tracking: 2)
                }
            }
            Spacer()
            if let weather = connection.weather {
                HStack(spacing: 8) {
                    Image(systemName: weather.symbol).symbolRenderingMode(.multicolor).font(.system(size: 18))
                    VStack(alignment: .leading, spacing: 0) {
                        Text("\(weather.temp)°").font(HUD.mono(16, .light)).foregroundStyle(HUD.text)
                        Text("H\(weather.high)° L\(weather.low)°").hudLabel(8, color: HUD.dim, tracking: 1)
                    }
                }
            }
            LinkPill(connection: connection)
            Toggle(isOn: Binding(get: { model.session.speakReplies }, set: { model.session.speakReplies = $0 })) {
                Image(systemName: model.session.speakReplies ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .foregroundStyle(HUD.cyan)
            }
            .toggleStyle(.button)
            .buttonStyle(.plain)
            .help("Speak typed replies aloud")
        }
        .padding(.horizontal, 22)
        .frame(height: 64)
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, HUD.cyan.opacity(0.3), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(height: 1)
        }
    }
}

private struct LinkPill: View {
    let connection: Connection

    var body: some View {
        let online = connection.isConnected
        let tint = online ? HUD.green : HUD.red
        HStack(spacing: 7) {
            Circle().fill(tint).frame(width: 6, height: 6).shadow(color: tint, radius: 4)
            Text(online ? "ONLINE" : (connection.status == .connecting ? "LINKING" : "OFFLINE")).hudLabel(9, color: tint)
            if online, let ms = connection.latencyMs { Text("\(ms) MS").hudLabel(9, color: HUD.dim, tracking: 1) }
            if connection.ownerDevice {
                Rectangle().fill(HUD.faint).frame(width: 1, height: 10)
                Image(systemName: "checkmark.shield.fill").font(.system(size: 9)).foregroundStyle(HUD.cyan)
                Text("OWNER").hudLabel(9, color: HUD.cyan)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(Capsule().fill(tint.opacity(0.07)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.3), lineWidth: 1))
        .onTapGesture { if !online { connection.reconnectNow() } }
        .help(online ? "Connected to Astra" : "Click to reconnect")
    }
}

// MARK: Centre

private struct CenterStage: View {
    let model: AppModel
    @State private var typed = ""
    @FocusState private var typing: Bool

    var body: some View {
        let session = model.session
        let online = model.connection.isConnected
        let color = HUD.color(for: session.stage, online: online)
        VStack(spacing: 14) {
            ZStack {
                ReactorCore(stage: session.stage, level: session.level, online: online)
                    .frame(width: 340, height: 340)
                    .onTapGesture { session.toggleListening() }
            }
            .frame(height: 340)
            .padding(.top, 8)

            VStack(spacing: 6) {
                Text(HUD.stageName(session.stage, online: online)).hudLabel(12, color: color, tracking: 5)
                Text(session.stage == .listening ? "TAP ⌥SPACE AGAIN OR PAUSE TO SEND" : "HOLD ⌥SPACE TO TALK · TAP THE CORE")
                    .hudLabel(8.5, color: HUD.faint, tracking: 2)
            }

            ConversationLog(session: session)
                .frame(maxHeight: .infinity)

            HStack(spacing: 10) {
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold)).foregroundStyle(HUD.cyan)
                TextField("", text: $typed, prompt: Text("Ask Astra anything…").foregroundStyle(HUD.faint))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(HUD.text)
                    .focused($typing)
                    .onSubmit { session.send(typed); typed = "" }
                if session.isBusy {
                    Button { session.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 11)).foregroundStyle(HUD.amber)
                    }
                    .buttonStyle(.plain).help("Stop")
                }
                Button { session.toggleListening() } label: {
                    Image(systemName: session.stage == .listening ? "waveform" : "mic.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(session.stage == .listening ? HUD.base : HUD.cyan)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(session.stage == .listening ? HUD.cyan : HUD.cyan.opacity(0.1)))
                        .symbolEffect(.variableColor.iterative, isActive: session.stage == .listening)
                }
                .buttonStyle(.plain)
                .help("Talk")
            }
            .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 6)
            .background(Capsule().fill(HUD.panel.opacity(0.85)))
            .overlay(Capsule().strokeBorder(HUD.cyan.opacity(typing ? 0.55 : 0.2), lineWidth: 1))
            .shadow(color: HUD.cyan.opacity(typing ? 0.25 : 0), radius: 12)
            .padding(.bottom, 14)
        }
        .animation(.easeInOut(duration: 0.25), value: session.stage)
    }
}

private struct ConversationLog: View {
    let session: AstraSession

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if session.turns.isEmpty {
                        Text("Conversation log is empty. Say something, sir.")
                            .font(HUD.mono(11)).foregroundStyle(HUD.faint)
                            .frame(maxWidth: .infinity).padding(.top, 20)
                    }
                    ForEach(session.turns) { turn in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(turn.who == .you ? "YOU" : "ASTRA")
                                .hudLabel(8.5, color: turn.who == .you ? HUD.dim : HUD.cyan, tracking: 1.6)
                                .frame(width: 44, alignment: .leading)
                            Text(turn.text.isEmpty ? "…" : turn.text)
                                .font(.system(size: 13.5))
                                .foregroundStyle(turn.who == .you ? HUD.dim : HUD.text)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(turn.at, format: .dateTime.hour().minute()).font(HUD.mono(9)).foregroundStyle(HUD.faint)
                        }
                        .id(turn.id)
                    }
                }
                .padding(16)
            }
            .onChange(of: session.turns.last?.text) {
                if let last = session.turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .frame(maxWidth: 640)
        .background(RoundedRectangle(cornerRadius: 14).fill(HUD.panel.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(HUD.cyan.opacity(0.1), lineWidth: 1))
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08),
                                     .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom))
    }
}

// MARK: Status strip

private struct StatusStrip: View {
    let model: AppModel

    var body: some View {
        let h = model.health
        HStack(spacing: 22) {
            item("CORE", h.map { "v\($0.version)" })
            item("BRAIN", h?.model)
            item("VOICE", h?.voice)
            item("MEMORY", h.map { "\($0.memories) FACTS" })
            item("UPTIME", h.map { uptime($0.uptime) })
            item("DEVICES", h.map { "\($0.clients)" })
            item("IDENTITY", model.connection.ownerDevice ? "OWNER · SIR" : "GUEST")
            Spacer()
            Text("⌥SPACE TALK   ⌥⇧SPACE COMMAND CENTER").hudLabel(8.5, color: HUD.faint, tracking: 1.6)
        }
        .padding(.horizontal, 22)
        .frame(height: 32)
        .background(HUD.base.opacity(0.7))
        .overlay(alignment: .top) { Rectangle().fill(HUD.cyan.opacity(0.15)).frame(height: 1) }
    }

    private func item(_ name: String, _ value: String?) -> some View {
        HStack(spacing: 6) {
            Text(name).hudLabel(8.5, color: HUD.cyan.opacity(0.6), tracking: 1.6)
            Text((value?.isEmpty == false ? value! : "—").uppercased()).font(HUD.mono(9.5)).foregroundStyle(HUD.dim)
        }
    }

    private func uptime(_ seconds: Int) -> String {
        let d = seconds / 86_400, h = seconds % 86_400 / 3600, m = seconds % 3600 / 60
        return d > 0 ? "\(d)D \(h)H" : "\(h)H \(m)M"
    }
}
