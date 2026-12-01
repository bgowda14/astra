import SwiftUI

/// Spotify on the display phone: now playing, controls, volume, and Up next
/// (tap a song to jump to it).
struct MusicPage: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(AppState.self) private var appState

    var body: some View {
        let music = connection.music
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: "Music", subtitle: music.device.isEmpty ? "Spotify" : "Spotify · \(music.device)")
                if music.signedIn {
                    NowPlayingCard(music: music)
                } else {
                    ConnectCard()
                }
            }
            .frame(width: 330)

            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "Up next", symbol: "list.bullet")
                    .padding(.top, 50)
                if music.queue.isEmpty {
                    GlassCard(cornerRadius: 22, padding: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(music.signedIn ? "Nothing queued" : "Not connected yet")
                                .font(.system(size: 16, weight: .semibold))
                            Text("Say “Astra, play …” or “add … to the queue”")
                                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                        }
                    }
                } else {
                    PagerScrollView(page: .music) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(music.queue.enumerated()), id: \.offset) { i, song in
                                QueueRow(number: i + 1, song: song) {
                                    connection.musicControl("play_queued", index: i)
                                }
                            }
                        }
                        .padding(.bottom, 20)
                    }
                }
            }
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, 24)
        .onChange(of: appState.visiblePage == .music, initial: true) { _, visible in
            if visible { connection.refreshMusic() }
        }
    }
}

private struct NowPlayingCard: View {
    @Environment(ConnectionManager.self) private var connection
    let music: ConnectionManager.MusicState

    var body: some View {
        GlassCard(cornerRadius: 26, padding: 18) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    Artwork(url: music.track?.art, size: 92)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(music.track?.title ?? "Nothing playing")
                            .font(.system(size: 19, weight: .semibold))
                            .lineLimit(2)
                        Text(music.track?.artist ?? "Say “Astra, play something”")
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                if let track = music.track {
                    ProgressBar(music: music, duration: track.durationMs)
                }

                HStack(spacing: 34) {
                    ControlButton(symbol: "backward.fill", size: 20) { connection.musicControl("previous") }
                    ControlButton(symbol: music.playing ? "pause.fill" : "play.fill", size: 30, prominent: true) {
                        connection.musicControl("toggle")
                    }
                    ControlButton(symbol: "forward.fill", size: 20) { connection.musicControl("next") }
                }
                .frame(maxWidth: .infinity)

                if SystemVolume.isDisplayPhone {
                    VolumeRow()
                }

                if !music.error.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(music.error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.amber)
                        if music.error.contains("isn't open"), SystemVolume.isDisplayPhone,
                           let url = URL(string: "spotify:") {
                            Button("Open Spotify") { UIApplication.shared.open(url) }
                                .font(.system(size: 13, weight: .semibold))
                                .buttonStyle(.plain)
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .glassEffect(.regular.interactive(), in: .capsule)
                        }
                    }
                }
            }
        }
        .animation(.smooth, value: music.track?.uri)
    }
}

private struct ProgressBar: View {
    let music: ConnectionManager.MusicState
    let duration: Int

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = music.progress(at: context.date)
            VStack(spacing: 4) {
                GeometryReader { geo in
                    Capsule().fill(.white.opacity(0.15))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Theme.mint)
                                .frame(width: duration > 0 ? geo.size.width * CGFloat(now) / CGFloat(duration) : 0)
                        }
                }
                .frame(height: 4)
                HStack {
                    Text(Self.time(now))
                    Spacer()
                    Text(Self.time(duration))
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.45))
            }
        }
    }

    static func time(_ ms: Int) -> String {
        let s = max(ms, 0) / 1000
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct VolumeRow: View {
    @Environment(AppState.self) private var appState
    private var volume: SystemVolume { SystemVolume.shared }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill").font(.system(size: 12))
            Slider(value: Binding(get: { volume.level }, set: { volume.set($0) }), in: 0...1)
                .tint(Theme.mint)
                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in appState.lockPager() })
            Image(systemName: "speaker.wave.3.fill").font(.system(size: 12))
        }
        .foregroundStyle(.white.opacity(0.55))
    }
}

private struct ControlButton: View {
    let symbol: String
    var size: CGFloat
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: prominent ? 62 : 44, height: prominent ? 62 : 44)
                .foregroundStyle(prominent ? .black : .white)
                .background { if prominent { Circle().fill(.white) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .light), trigger: symbol)
    }
}

private struct QueueRow: View {
    let number: Int
    let song: ConnectionManager.Song
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 12) {
                Text("\(number)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 20)
                Artwork(url: song.art, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(song.artist).font(.system(size: 12)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "play.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.35))
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play \(song.title) by \(song.artist)")
    }
}

private struct Artwork: View {
    let url: String?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url.flatMap(URL.init(string:))) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Image(systemName: "music.note")
                .font(.system(size: size * 0.35))
                .foregroundStyle(.white.opacity(0.35))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.white.opacity(0.06))
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.16))
    }
}

/// Not connected yet: where to do it (once, from any browser at home).
private struct ConnectCard: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        GlassCard(cornerRadius: 26, padding: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 30))
                    .foregroundStyle(Theme.mint)
                Text("Connect Spotify")
                    .font(.system(size: 19, weight: .semibold))
                Text("On the laptop, open")
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6))
                Text("127.0.0.1:8000/spotify")
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.cyan)
                Text("Paste your Spotify app's Client ID and sign in. Music then plays on this display.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
            }
        }
    }
}
