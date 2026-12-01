import SwiftUI

/// The TV remote as a page of its own: playback, arrows with OK, and volume.
/// Hold an arrow or a volume button to repeat it.
struct TVControlPage: View {
    @Environment(ConnectionManager.self) private var connection
    @State private var sender = RemoteSender()
    @State private var presses = 0

    private enum Press {
        case key(String)
        case button(CouchTV.Button)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .bottom) {
                    PageHeader(title: "Remote", subtitle: "Living room TV")
                    Spacer()
                    TVRemoteButton()
                }
                HStack(spacing: 8) {
                    round("backward.end.fill", "Previous", .key("previous"))
                    round("play.fill", "Play", .key("play"))
                    round("pause.fill", "Pause", .key("pause"))
                    round("forward.end.fill", "Next", .key("next"))
                }
                HStack(spacing: 8) {
                    round("arrow.uturn.backward", "Back", .key("back"))
                    round("house.fill", "TV home", .key("home"))
                    round("speaker.slash.fill", "Mute the TV", .button(.mute))
                    round("power", "TV power", .button(.power), tint: Theme.nightRed)
                }
                Text(sender.problem ?? " ")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.amber)
                    .lineLimit(2, reservesSpace: true)
            }
            .frame(width: 248)

            Spacer(minLength: 16)
            arrows
            Spacer(minLength: 16)
            volume
        }
        .foregroundStyle(.white)
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, 24)
        .sensoryFeedback(.impact(weight: .light), trigger: presses)
    }

    private var arrows: some View {
        ZStack {
            arrow("chevron.up", "Up", "up", width: 90, height: 68).offset(y: -82)
            arrow("chevron.down", "Down", "down", width: 90, height: 68).offset(y: 82)
            arrow("chevron.left", "Left", "left", width: 68, height: 90).offset(x: -82)
            arrow("chevron.right", "Right", "right", width: 68, height: 90).offset(x: 82)
            Button {
                send(.key("ok"))
            } label: {
                Text("OK")
                    .font(.system(size: 22, weight: .bold))
                    .frame(width: 90, height: 90)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(Theme.cyan.opacity(0.35)).interactive(), in: .circle)
        }
        .frame(width: 240, height: 240)
        .glassEffect(.regular, in: .circle)
    }

    private var volume: some View {
        VStack(spacing: 0) {
            arrow("plus", "TV volume up", .button(.volumeUp), width: 72, height: 92)
            VStack(spacing: 4) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 14, weight: .medium))
                Text("VOL").font(.system(size: 10, weight: .semibold)).tracking(1.6)
            }
            .foregroundStyle(.white.opacity(0.55))
            .frame(height: 52)
            arrow("minus", "TV volume down", .button(.volumeDown), width: 72, height: 92)
        }
        .glassEffect(.regular, in: .capsule)
    }

    private func round(_ symbol: String, _ label: String, _ press: Press, tint: Color = .white) -> some View {
        Button {
            send(press)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 56, height: 56)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }

    private func arrow(_ symbol: String, _ label: String, _ key: String,
                       width: CGFloat, height: CGFloat) -> some View {
        arrow(symbol, label, .key(key), width: width, height: height)
    }

    /// A button that repeats while held.
    private func arrow(_ symbol: String, _ label: String, _ press: Press,
                       width: CGFloat, height: CGFloat) -> some View {
        Button {
            send(press)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .semibold))
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(.white)
        .buttonRepeatBehavior(.enabled)
        .accessibilityLabel(label)
    }

    private func send(_ press: Press) {
        presses += 1
        sender.send {
            let astra = { (path: String) in connection.astraURL(path) }
            switch press {
            case .key(let name): return await CouchTV.key(name, astra: astra)
            case .button(let button): return await CouchTV.press(button, astra: astra)
            }
        }
    }
}

/// Sends presses to the TV one at a time, in the order they were made.
@MainActor
@Observable
private final class RemoteSender {
    typealias Job = @MainActor () async -> String?

    private(set) var problem: String?
    private var waiting: [Job] = []
    private var sending = false

    func send(_ job: @escaping Job) {
        // A held button mustn't pile up presses the TV would still be acting on later.
        guard waiting.count < 3 else { return }
        waiting.append(job)
        guard !sending else { return }
        sending = true
        Task {
            while !waiting.isEmpty {
                problem = await waiting.removeFirst()()
                // After a failure the presses behind it would only fail too.
                if problem != nil { waiting.removeAll() }
            }
            sending = false
        }
    }
}
