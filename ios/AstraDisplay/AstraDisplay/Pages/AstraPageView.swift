import SwiftUI

struct AstraPageView: View {
    @Environment(VoiceEngine.self) private var voice
    @Environment(AppState.self) private var appState

    private var caption: String {
        switch voice.permission {
        case .denied: return "Microphone is off"
        case .unavailable: return "Voice isn't available"
        default: break
        }
        switch voice.phase {
        case .off: return "Waking up…"
        case .armed: return "Astra"
        case .listening: return "Listening…"
        case .thinking: return "Thinking…"
        case .speaking: return "Speaking"
        }
    }

    private var hint: String {
        switch voice.permission {
        case .denied: return "Allow Microphone and Speech Recognition in Settings"
        case .unavailable: return "Speech recognition isn't ready on this device"
        default: break
        }
        switch voice.phase {
        case .armed: return "Say “Hey Astra”, or tap the ball"
        case .listening: return "After Astra answers, say “Astra” again"
        case .speaking: return "Tap the ball to interrupt"
        default: return " "
        }
    }

    private var button: (title: String, symbol: String) {
        switch voice.phase {
        case .off: ("Waking up…", "sparkle")
        case .armed: ("Talk to Astra", "mic.fill")
        case .listening: ("Listening…", "waveform")
        case .thinking: ("Thinking…", "ellipsis")
        case .speaking: ("Speaking", "stop.fill")
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // The ball itself is drawn behind the pages (see RootView); this is
            // the spot you tap.
            VStack(spacing: 8) {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { tap() }
                    .accessibilityElement()
                    .accessibilityLabel(caption)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { tap() }
                    .sensoryFeedback(.impact(weight: .light), trigger: voice.phase)
                Group {
                    if voice.permission == .denied {
                        DropletButton(title: "Turn on the microphone", symbol: "chevron.right") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    } else {
                        DropletButton(title: button.title, symbol: button.symbol) { tap() }
                    }
                }
                Text(hint)
                    .font(.astra(size: 12, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.opacity)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .frosted(in: .capsule)
                    .opacity(hint == " " ? 0 : 1)
            }
            .frame(maxWidth: .infinity)
            .animation(.smooth(duration: 0.4), value: voice.phase)

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: -2) {
                            Text(caption)
                                .font(.astra(size: 24)).tracking(-0.7)
                                .contentTransition(.opacity)
                                .animation(.smooth(duration: 0.3), value: caption)
                                .lineLimit(1).minimumScaleFactor(0.8)
                            Text(voice.usingNewRecognizer ? "Apple Speech · new" : "Apple Speech · classic")
                                .font(.astra(size: 12))
                                .foregroundStyle(Theme.ink.opacity(0.7))
                        }
                        Spacer()
                        TVRemoteButton(size: 36)
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                if voice.history.isEmpty && voice.liveText.isEmpty {
                                    ChatBubble(line: ChatLine(fromAstra: true, text: "I'm listening for my name. Try “Hey Astra, what time is it?” or “Hey Astra, lights off.”"))
                                }
                                ForEach(voice.history) { line in
                                    ChatBubble(line: line)
                                        .transition(.move(edge: .bottom).combined(with: .opacity))
                                }
                                if !voice.liveText.isEmpty {
                                    ChatBubble(line: ChatLine(fromAstra: false, text: voice.liveText + "…"), live: true)
                                }
                                Color.clear.frame(height: 1).id("bottom")
                            }
                            .animation(.smooth(duration: 0.3), value: voice.history)
                        }
                        .scrollIndicators(.hidden)
                        // Scrolling the conversation shouldn't flip pages.
                        .simultaneousGesture(DragGesture().onChanged { _ in appState.lockPager() })
                        .onChange(of: voice.history.count) { withAnimation { proxy.scrollTo("bottom") } }
                        .onChange(of: voice.liveText) { proxy.scrollTo("bottom") }
                    }
                }
                .foregroundStyle(Theme.ink)
                .padding(18)
                .frame(width: 340)
                .panel(.frost, radius: 34)
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, Theme.pageVertical)
    }

    private func tap() {
        appState.ballPokes += 1
        voice.tapOrb()
    }
}

private struct ChatBubble: View {
    let line: ChatLine
    var live = false

    var body: some View {
        HStack {
            if !line.fromAstra { Spacer(minLength: 40) }
            Text(line.text)
                .font(.astra(size: 15))
                .foregroundStyle(line.fromAstra ? Theme.ink : live ? Theme.ink.opacity(0.7) : Theme.onSolid)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background {
                    let bubble = RoundedRectangle(cornerRadius: 20, style: .continuous)
                    if line.fromAstra {
                        bubble.fill(Theme.paper.opacity(0.85))
                    } else if live {
                        bubble.fill(Theme.paper.opacity(0.35))
                            .overlay(bubble.strokeBorder(Theme.rose, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    } else {
                        bubble.fill(Theme.solid)
                    }
                }
            if line.fromAstra { Spacer(minLength: 40) }
        }
    }
}
