import SwiftUI

struct LightsPage: View {
    @Environment(LightsStore.self) private var lights

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(title: "Lights", subtitle: lights.linked ? "WiZ · All bulbs" : "WiZ · \(lights.active.name)")
                ColorWheel()
                    .frame(width: 236, height: 236)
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
        @Bindable var lights = lights
        HStack(spacing: 10) {
            Button {
                lights.setAll(!lights.anyOn)
            } label: {
                Label(lights.anyOn ? "All off" : "All on", systemImage: "power")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(lights.anyOn ? .black : .white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Capsule().fill(lights.anyOn ? AnyShapeStyle(Theme.amber) : AnyShapeStyle(.white.opacity(0.1))))
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.impact, trigger: lights.anyOn)

            Spacer()

            Toggle(isOn: $lights.linked) {
                Label("Link", systemImage: lights.linked ? "link" : "personalhotspot.slash")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .toggleStyle(.switch)
            .tint(Theme.cyan)
            .fixedSize()
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .padding(.trailing, 8)
        .glassEffect(.regular, in: .capsule)
    }
}

private struct BulbCard: View {
    @Environment(LightsStore.self) private var lights
    let bulb: Bulb

    private var isTarget: Bool { lights.linked || lights.selected == bulb.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: bulb.isOn ? "lightbulb.fill" : "lightbulb")
                    .font(.system(size: 22))
                    .foregroundStyle(bulb.isOn ? bulb.color : .white.opacity(0.35))
                    .shadow(color: bulb.isOn ? bulb.color : .clear, radius: 10)
                    .contentTransition(.symbolEffect(.replace))
                Spacer()
                Button {
                    lights.toggle(bulb.id)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(bulb.isOn ? .black : .white.opacity(0.7))
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(bulb.isOn ? AnyShapeStyle(bulb.color) : AnyShapeStyle(.white.opacity(0.1))))
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.impact(weight: .light), trigger: bulb.isOn)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(bulb.name).font(.system(size: 15, weight: .semibold))
                Text(bulb.isOn ? "\(Int(bulb.brightness * 100))%" : "Off")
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
                .fill(bulb.color.opacity(bulb.isOn ? 0.18 * bulb.brightness + 0.05 : 0))
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .strokeBorder(isTarget && !lights.linked ? Theme.cyan.opacity(0.8) : .clear, lineWidth: 1.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 24))
        .onTapGesture { if !lights.linked { lights.selected = bulb.id } }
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
