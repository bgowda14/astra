import ActivityKit
import SwiftUI
import WidgetKit

@main
struct AstraIslandBundle: WidgetBundle {
    var body: some Widget { AstraIslandActivity() }
}

struct AstraIslandActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: IslandAttributes.self) { context in
            // Lock Screen and banner.
            HStack(spacing: 14) {
                Orb(size: 30)
                Words(state: context.state)
                Spacer(minLength: 0)
                Bars(state: context.state, height: 26)
            }
            .padding(18)
            .activityBackgroundTint(.black.opacity(0.85))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Orb(size: 30).padding(.leading, 4) }
                DynamicIslandExpandedRegion(.trailing) { Bars(state: context.state, height: 26).padding(.trailing, 4) }
                DynamicIslandExpandedRegion(.bottom) {
                    Words(state: context.state)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                }
            } compactLeading: {
                Orb(size: 20)
            } compactTrailing: {
                Bars(state: context.state, height: 16)
            } minimal: {
                Orb(size: 18)
            }
            .keylineTint(Color(red: 0.98, green: 0.55, blue: 0.62))
        }
    }
}

private let glow = LinearGradient(
    colors: [Color(red: 1.00, green: 0.76, blue: 0.74), Color(red: 0.95, green: 0.38, blue: 0.48)],
    startPoint: .topLeading, endPoint: .bottomTrailing)

private struct Orb: View {
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(RadialGradient(colors: [Color(red: 1, green: 0.86, blue: 0.87), Color(red: 0.96, green: 0.50, blue: 0.58),
                                          Color(red: 0.78, green: 0.22, blue: 0.38)],
                                 center: .init(x: 0.34, y: 0.28), startRadius: 0, endRadius: size * 0.82))
            .overlay(Ellipse().fill(.white.opacity(0.85)).blur(radius: size * 0.04)
                .frame(width: size * 0.24, height: size * 0.15).offset(x: -size * 0.16, y: -size * 0.24))
            .frame(width: size, height: size)
    }
}

/// Sound bars that follow your voice, one step per update.
private struct Bars: View {
    let state: IslandAttributes.ContentState
    let height: CGFloat
    private static let shape: [Double] = [0.45, 0.75, 1, 0.65, 0.85]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(Self.shape.indices, id: \.self) { i in
                let loud = state.level
                Capsule()
                    .fill(glow)
                    .frame(width: 3, height: max(3, height * Self.shape[i] * loud))
            }
        }
        .frame(height: height)
    }
}

private struct Words: View {
    let state: IslandAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
            Text(state.text)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(state.stage == .failed ? .orange : .white)
                .lineLimit(3)
        }
    }

    /// What you said, once Astra is working on it or answering.
    private var label: String {
        if !state.heard.isEmpty { return "“\(state.heard)”" }
        return state.stage == .listening ? "Astra is listening" : "Astra"
    }
}
