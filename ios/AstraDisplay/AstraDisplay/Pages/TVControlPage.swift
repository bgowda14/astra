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
        HStack(spacing: Theme.gap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    PageHeader(title: "Remote", subtitle: "Living room TV")
                    Spacer()
                    TVRemoteButton()
                }
                Spacer(minLength: 0)
                Text(sender.problem ?? " ")
                    .font(.astra(size: 12, weight: .medium))
                    .foregroundStyle(Theme.alarm)
                    .lineLimit(2, reservesSpace: true)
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
                    round("power", "TV power", .button(.power), tint: Theme.alarm)
                }
            }
            .padding(18)
            .frame(width: 270)
            .frame(maxHeight: .infinity)
            .panel(.frost, radius: 34)

            arrows
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .panel(.paper, radius: 34)

            volume
        }
        .foregroundStyle(Theme.ink)
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, Theme.pageVertical)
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
                    .font(.astra(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 92, height: 92)
                    .background(Circle().fill(Theme.blush))
                    .contentShape(Circle())
            }
            .buttonStyle(Squish())
        }
        .frame(width: 250, height: 250)
        .background(Theme.inset, in: .circle)
    }

    private var volume: some View {
        VStack(spacing: 0) {
            arrow("plus", "TV volume up", .button(.volumeUp), width: 78, height: 104)
            VStack(spacing: 4) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 14, weight: .medium))
                Text("Volume").font(.astra(size: 12, weight: .medium))
            }
            .foregroundStyle(Theme.ink.opacity(0.7))
            .frame(maxHeight: .infinity)
            arrow("minus", "TV volume down", .button(.volumeDown), width: 78, height: 104)
        }
        .frame(maxHeight: .infinity)
        .background(Theme.coal, in: .capsule)
        .environment(\.colorScheme, .dark)
    }

    private func round(_ symbol: String, _ label: String, _ press: Press, tint: Color = Theme.ink) -> some View {
        Button {
            send(press)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 52, height: 52)
                .background(Circle().fill(Theme.paper.opacity(0.9)))
                .contentShape(Circle())
        }
        .buttonStyle(Squish())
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
        .tint(Theme.ink)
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
