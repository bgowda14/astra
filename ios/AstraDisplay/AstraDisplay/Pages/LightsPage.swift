import SwiftUI

struct LightsPage: View {
    @Environment(LightsStore.self) private var lights

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(title: "Lights", subtitle: subtitle)
                ColorWheel()
                    .frame(width: 208, height: 208)
                    .frame(width: 236)
                    .padding(.leading, 18)
                TargetPicker()
                    .frame(width: 236)
                    .padding(.leading, 18)
            }

            VStack(spacing: 12) {
                ControlBar()
                    .padding(.top, 50)
                HStack(spacing: 12) {
                    ForEach(lights.bulbs) { bulb in
                        BulbCard(bulb: bulb)
                    }
                }
                BrightnessCard()
                MoodRow()
            }
            .frame(width: 330)
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.smooth(duration: 0.35), value: lights.bulbs)
        .animation(.smooth(duration: 0.35), value: lights.linked)
    }

    /// Says when a sync can't see the video, so its button never looks broken.
    private var subtitle: String {
        guard lights.anySyncing else { return "WiZ" }
        switch lights.syncStatus {
        case "following": return "Following the TV"
        case "no tv": return "TizenTube isn't connected"
        default: return "Waiting for a video"
        }
    }
}

/// Which bulbs the wheel, brightness and moods change. (Tapping a bulb's
/// square turns it on or off, so it can't also be how you choose one.)
private struct TargetPicker: View {
    @Environment(LightsStore.self) private var lights

    var body: some View {
        HStack(spacing: 4) {
            choice("Both", chosen: lights.linked) { lights.linked = true }
            ForEach(lights.bulbs) { bulb in
                choice(bulb.name, chosen: !lights.linked && lights.selected == bulb.id) {
                    lights.selected = bulb.id
                    lights.linked = false
                }
            }
        }
        .padding(4)
        .glassEffect(.regular, in: .capsule)
    }

    private func choice(_ name: String, chosen: Bool, pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(chosen ? .black : .white.opacity(0.7))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(Capsule().fill(chosen ? AnyShapeStyle(.white) : AnyShapeStyle(.clear)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Change \(name)")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

// MARK: - Color wheel

private struct ColorWheel: View {
    @Environment(LightsStore.self) private var lights
    @Environment(AppState.self) private var appState

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let radius = size / 2
            let bulb = lights.active
            let angle = bulb.hue * 2 * .pi
            let knob = CGPoint(x: radius + cos(angle) * bulb.saturation * radius,
                               y: radius + sin(angle) * bulb.saturation * radius)

            ZStack {
                // Glow behind the wheel in the current color.
                Circle()
                    .fill(bulb.color.opacity(lights.anyOn ? 0.55 : 0))
                    .blur(radius: 40)
                    .scaleEffect(1.05)

                Circle()
                    .fill(AngularGradient(
                        colors: stride(from: 0.0, through: 1.0, by: 1.0 / 12).map {
                            Color(hue: $0, saturation: 1, brightness: 1)
                        },
                        center: .center))
                Circle()
                    .fill(RadialGradient(colors: [.white, .white.opacity(0)],
                                         center: .center, startRadius: 0, endRadius: radius))
                Circle()
                    .strokeBorder(.white.opacity(0.25), lineWidth: 1)

                Circle()
                    .fill(bulb.color)
                    .frame(width: 34, height: 34)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 3))
                    .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                    .position(knob)
            }
            .saturation(lights.anyOn ? 1 : 0.15)
            .opacity(lights.anyOn ? 1 : 0.6)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        appState.lockPager()
                        let dx = value.location.x - radius
                        let dy = value.location.y - radius
                        var a = atan2(dy, dx)
                        if a < 0 { a += 2 * .pi }
                        lights.setColor(hue: a / (2 * .pi),
                                        saturation: min(hypot(dx, dy) / radius, 1))
                    }
                    .onEnded { _ in appState.lockPager() })
            .sensoryFeedback(.selection, trigger: Int(bulb.hue * 24))
        }
    }
}

// MARK: - Controls

private struct ControlBar: View {
    @Environment(LightsStore.self) private var lights

    var body: some View {
        HStack(spacing: 8) {
            pill(lights.anyOn ? "All off" : "All on", symbol: "power", lit: lights.anyOn, tint: Theme.amber) {
                lights.setAll(!lights.anyOn)
            }
            .sensoryFeedback(.impact, trigger: lights.anyOn)
            pill(lights.allSyncing ? "Stop sync" : "Sync all to TV", symbol: "tv", lit: lights.allSyncing, tint: Theme.cyan) {
                lights.setSync(nil, !lights.allSyncing)
            }
            .sensoryFeedback(.impact, trigger: lights.allSyncing)
        }
        .padding(6)
        .glassEffect(.regular, in: .capsule)
    }

    private func pill(_ title: String, symbol: String, lit: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(lit ? .black : .white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Capsule().fill(lit ? AnyShapeStyle(tint) : AnyShapeStyle(.white.opacity(0.1))))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The whole square turns the bulb on or off; the TV button puts it on or off sync.
private struct BulbCard: View {
    @Environment(LightsStore.self) private var lights
    let bulb: Bulb

    private var glow: Color { bulb.syncing ? Theme.cyan : bulb.color }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: bulb.lit ? "lightbulb.fill" : "lightbulb")
                .font(.system(size: 22))
                .foregroundStyle(bulb.lit ? glow : .white.opacity(0.35))
                .shadow(color: bulb.lit ? glow : .clear, radius: 10)
                .contentTransition(.symbolEffect(.replace))
                .frame(height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(bulb.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text(bulb.syncing ? "Synced to TV" : bulb.isOn ? "\(Int(bulb.brightness * 100))%" : "Off")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.5))
                    .contentTransition(.numericText())
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 24)
                .fill(glow.opacity(bulb.lit ? 0.18 * bulb.brightness + 0.08 : 0))
        }
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
        .contentShape(RoundedRectangle(cornerRadius: 24))
        // A tap, not a Button: a Button also fires when a page swipe starts and ends on it.
        .onTapGesture { lights.toggle(bulb.id) }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { lights.toggle(bulb.id) }
        .sensoryFeedback(.impact(weight: .light), trigger: bulb.lit)
        .accessibilityLabel("\(bulb.name), \(bulb.lit ? "on" : "off")")
        .overlay(alignment: .topTrailing) {
            Button {
                lights.setSync(bulb.id, !bulb.syncing)
            } label: {
                Label("Sync", systemImage: "tv")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(bulb.syncing ? .black : .white.opacity(0.8))
                    .padding(.horizontal, 11).padding(.vertical, 8)
                    .background(Capsule().fill(bulb.syncing ? AnyShapeStyle(Theme.cyan) : AnyShapeStyle(.white.opacity(0.12))))
                    .padding(8)                       // easier to hit than it looks
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(4)
            .sensoryFeedback(.selection, trigger: bulb.syncing)
            .accessibilityLabel("Sync \(bulb.name) with the TV, \(bulb.syncing ? "on" : "off")")
        }
    }
}

private struct BrightnessCard: View {
    @Environment(LightsStore.self) private var lights

    var body: some View {
        let binding = Binding(get: { lights.active.brightness },
                              set: { lights.setBrightness($0) })
        HStack(spacing: 12) {
            Image(systemName: "sun.min.fill").foregroundStyle(.white.opacity(0.5))
            Slider(value: binding, in: 0.05...1)
                .tint(lights.active.color)
            Image(systemName: "sun.max.fill").foregroundStyle(.white.opacity(0.8))
        }
        .font(.system(size: 14))
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
    }
}

private struct MoodRow: View {
    @Environment(LightsStore.self) private var lights

    var body: some View {
        HStack(spacing: 8) {
            ForEach(LightMood.allCases) { mood in
                let (h, s, _) = mood.values
                Button {
                    lights.apply(mood)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: mood.symbol)
                            .font(.system(size: 15))
                            .foregroundStyle(Color(hue: h, saturation: max(s, 0.35), brightness: 1))
                        Text(mood.rawValue)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
