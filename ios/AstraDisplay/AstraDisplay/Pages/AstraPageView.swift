import SwiftUI

struct AstraPageView: View {
    @Environment(VoiceEngine.self) private var voice
    @Environment(AppState.self) private var appState

    private var orbState: OrbState {
        switch voice.phase {
        case .off, .armed: .idle
        case .listening: .listening
        case .thinking: .thinking
        case .speaking: .speaking
        }
    }

    private var caption: String {
        switch voice.permission {
        case .denied: return "Microphone is off"
        case .unavailable: return "Voice isn't available"
        default: break
        }
        switch voice.phase {
        case .off: return "Waking up…"
        case .armed: return "Say “Hey Astra”"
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
        case .armed: return "Or tap the orb to talk"
        case .listening: return "Listening · after Astra answers, say “Astra” again"
        case .speaking: return "Tap the orb to interrupt"
        default: return " "
        }
    }

    var body: some View {
        HStack(spacing: 28) {
            VStack(spacing: 18) {
                OrbView(state: orbState, level: voice.phase == .listening ? voice.level : voice.level * 0.25)
                    .frame(width: 280, height: 280)
                    .contentShape(Circle())
                    .onTapGesture { voice.tapOrb() }
                    .sensoryFeedback(.impact(weight: .light), trigger: orbState)

                Text(caption)
                    .font(.system(size: 20, weight: .light))
                    .tracking(1)
                    .foregroundStyle(.white.opacity(0.85))
                    .contentTransition(.opacity)
                    .id(caption)
                    .transition(.blurReplace)

                Group {
                    if voice.permission == .denied {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .buttonStyle(.glass)
                    } else {
                        Text(hint)
                            .font(.system(size: 11, weight: .medium))
                            .tracking(1.2)
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.smooth(duration: 0.4), value: orbState)
            .animation(.smooth(duration: 0.4), value: caption)

            GlassCard(cornerRadius: 32, padding: 18) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        SectionLabel(text: "Conversation", symbol: "waveform")
                        Spacer()
                        if voice.phase != .listening && voice.phase != .off {
                            Text(voice.usingNewRecognizer ? "Apple Speech · new" : "Apple Speech · classic")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.3))
                        }
                        if voice.phase == .listening {
                            Label("Live", systemImage: "mic.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.mint)
                                .symbolEffect(.pulse)
                        }
                        TVRemoteButton(size: 30)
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
            }
            .frame(width: 360)
            .padding(.top, 60)
            .padding(.bottom, 30)
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
    }
}

private struct ChatBubble: View {
    let line: ChatLine
    var live = false

    var body: some View {
        HStack {
            if !line.fromAstra { Spacer(minLength: 40) }
            Text(line.text)
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(live ? 0.55 : (line.fromAstra ? 0.92 : 0.8)))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background {
                    if line.fromAstra {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(LinearGradient(colors: [Theme.blue.opacity(0.35), Theme.violet.opacity(0.25)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.cyan.opacity(0.25)))
                    } else {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(.white.opacity(live ? 0.05 : 0.08))
                            .overlay {
                                if live {
                                    RoundedRectangle(cornerRadius: 18)
                                        .strokeBorder(Theme.mint.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                }
                            }
                    }
                }
            if line.fromAstra { Spacer(minLength: 40) }
        }
    }
}
