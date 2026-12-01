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
            .keylineTint(Color(red: 0.40, green: 0.85, blue: 1.00))
        }
    }
}

private let glow = LinearGradient(
    colors: [Color(red: 0.40, green: 0.85, blue: 1.00), Color(red: 0.58, green: 0.40, blue: 1.00),
             Color(red: 0.96, green: 0.38, blue: 0.86)],
    startPoint: .topLeading, endPoint: .bottomTrailing)

private struct Orb: View {
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(glow)
            .overlay(Circle().fill(.black).padding(size * 0.22))
            .overlay(Circle().fill(glow).padding(size * 0.36).blur(radius: 1))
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
        return state.stage == .listening ? "ASTRA IS LISTENING" : "ASTRA"
    }
}
