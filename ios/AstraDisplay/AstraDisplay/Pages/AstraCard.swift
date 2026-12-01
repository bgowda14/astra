import AppIntents
import SwiftUI

/// The card that appears when you talk to Astra from the Action button: your
/// words as you say them, then the answer. It stays until you swipe it away.
struct AstraCard: View {
    let state: IslandAttributes.ContentState
    let running: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(Theme.accentGradient)
                    .overlay(Circle().fill(.black).padding(5))
                    .overlay(Circle().fill(Theme.accentGradient).padding(8))
                    .frame(width: 26, height: 26)
                Text(status)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 3) {
                    ForEach(Array([0.45, 0.75, 1, 0.65, 0.85].enumerated()), id: \.offset) { _, shape in
                        Capsule()
                            .fill(Theme.accentGradient)
                            .frame(width: 3.5, height: max(4, 24 * shape * (running ? state.level : 0)))
                    }
                }
                .frame(height: 24)
            }
            if !state.heard.isEmpty {
                Text(state.stage == .listening ? state.heard : "“\(state.heard)”")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            Text(words)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(state.text.isEmpty ? .secondary : .primary)
                .lineLimit(7)
                .frame(maxWidth: .infinity, alignment: .leading)
            if running {
                Button(intent: StopAstraIntent()) {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
            } else {
                Button(intent: AskAgainIntent()) {
                    Label("Ask again", systemImage: "mic.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Theme.violet)
            }
        }
        .padding(18)
    }

    private var status: String {
        switch state.stage {
        case .listening: "Listening"
        case .thinking: "Working on it"
        case .speaking, .done, .failed: "Astra"
        }
    }

    private var words: String {
        if !state.text.isEmpty { return state.text }
        return switch state.stage {
        case .listening: state.heard.isEmpty ? "What can I do for you\(AstraConfig.ownerName.map { ", " + $0 } ?? "")?" : "Anything else?"
        default: "…"
        }
    }
}
