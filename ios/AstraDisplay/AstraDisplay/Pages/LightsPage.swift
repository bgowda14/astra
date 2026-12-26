import SwiftUI

struct LightsPage: View {
    @Environment(LightsStore.self) private var lights

    var body: some View {
        HStack(spacing: Theme.gap) {
            VStack(alignment: .leading, spacing: 8) {
                PageHeader(title: "Lights", subtitle: subtitle)
                ColorWheel()
                    .frame(width: 196, height: 196)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                TargetPicker()
            }
            .padding(16)
            .frame(width: 272)
            .frame(maxHeight: .infinity)
            .panel(.paper, radius: 34)

            VStack(spacing: Theme.gap) {
                ControlBar()
                HStack(spacing: Theme.gap) {
                    ForEach(lights.bulbs) { bulb in
                        BulbCard(bulb: bulb)
                    }
                }
                .frame(maxHeight: .infinity)
                BrightnessCard()
                MoodRow()
            }
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, Theme.pageVertical)
        .foregroundStyle(Theme.ink)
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
        .background(Theme.inset, in: .capsule)
    }

    private func choice(_ name: String, chosen: Bool, pick: @escaping () -> Void) -> some View {
        Choice(title: name, chosen: chosen, height: 32, pick: pick)
            .accessibilityLabel("Change \(name)")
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
                    .blur(radius: 22)
                    .scaleEffect(1.02)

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
        HStack(spacing: 4) {
            Choice(title: lights.anyOn ? "All off" : "All on", symbol: "power", chosen: lights.anyOn, size: 14, height: 40) {
                lights.setAll(!lights.anyOn)
            }
            .sensoryFeedback(.impact, trigger: lights.anyOn)
            Choice(title: lights.allSyncing ? "Stop sync" : "Sync all to TV", symbol: "tv", chosen: lights.allSyncing, size: 14, height: 40) {
                lights.setSync(nil, !lights.allSyncing)
            }
            .sensoryFeedback(.impact, trigger: lights.allSyncing)
        }
        .padding(5)
        .frosted(in: .capsule)
    }
}

/// The whole square turns the bulb on or off; the TV button puts it on or off sync.
private struct BulbCard: View {
    @Environment(LightsStore.self) private var lights
    let bulb: Bulb

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: bulb.lit ? "lightbulb.fill" : "lightbulb")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(bulb.lit ? AnyShapeStyle(.black.opacity(0.75)) : AnyShapeStyle(Theme.ink.opacity(0.7)))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 38, height: 38)
                .background {
                    // The badge glows in the bulb's own colour.
                    Circle().fill(bulb.lit ? AnyShapeStyle(bulb.syncing ? AnyShapeStyle(Theme.blush) : AnyShapeStyle(bulb.color))
                                           : AnyShapeStyle(Theme.paper))
                        .shadow(color: bulb.lit ? bulb.color.opacity(0.9) : .clear, radius: 14)
                }
            Spacer(minLength: 4)
            Text(bulb.name).font(.astra(size: 22)).tracking(-0.6).lineLimit(1)
            Text(bulb.syncing ? "Synced to TV" : bulb.isOn ? "\(Int(bulb.brightness * 100))%" : "Off")
                .font(.astra(size: 13))
                .foregroundStyle(Theme.ink.opacity(0.72))
                .contentTransition(.numericText())
        }
        .foregroundStyle(Theme.ink)
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        // On is a black card, off is glass.
        .panel(bulb.lit ? .coal : .frost)
        .contentShape(RoundedRectangle(cornerRadius: 28))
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
                    .font(.astra(size: 12, weight: .semibold))
                    .foregroundStyle(bulb.syncing ? .white : bulb.lit ? .white.opacity(0.9) : Theme.ink)
                    .padding(.horizontal, 11).padding(.vertical, 8)
                    .background(Capsule().fill(bulb.syncing ? AnyShapeStyle(Color(red: 0.80, green: 0.25, blue: 0.40))
                                              : bulb.lit ? AnyShapeStyle(.white.opacity(0.16)) : AnyShapeStyle(Theme.paper)))
                    .padding(8)                       // easier to hit than it looks
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(5)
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
            Image(systemName: "sun.min.fill").foregroundStyle(Theme.ink.opacity(0.7))
            Slider(value: binding, in: 0.05...1)
                .tint(Theme.rose)
            Image(systemName: "sun.max.fill").foregroundStyle(Theme.ink.opacity(0.8))
        }
        .font(.system(size: 14))
        .padding(.horizontal, 18).padding(.vertical, 8)
        .frosted(in: .capsule)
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
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.black.opacity(0.7))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color(hue: h, saturation: max(s * 0.75, 0.3), brightness: 1)))
                        Text(mood.rawValue)
                            .font(.astra(size: 11, weight: .medium))
                            .foregroundStyle(Theme.ink.opacity(0.8))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .frosted(in: RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: true)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
