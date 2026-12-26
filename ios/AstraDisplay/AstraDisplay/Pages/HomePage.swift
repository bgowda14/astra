import SwiftUI

enum HomeMode: String, CaseIterable {
    case home = "Home", away = "Away"
    var symbol: String { self == .home ? "house.fill" : "figure.walk.departure" }
}

struct HomePage: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let camera = connection.camera
        HStack(spacing: Theme.gap) {
            CameraCard()
            VStack(spacing: Theme.gap) {
                HStack(alignment: .top) {
                    PageHeader(title: "Home", subtitle: "Security · Cats")
                    Spacer()
                    TVRemoteButton()
                }
                .padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .panel()

                ModeSwitch(mode: Binding(
                    get: { camera.isAway ? .away : .home },
                    set: { connection.setCameraMode(away: $0 == .away) }))

                VStack(alignment: .leading, spacing: 12) {
                    ActivityRow(symbol: "person.fill.viewfinder", tint: Theme.coral, title: "People while away",
                                detail: Self.seen(camera.lastPerson, never: camera.isAway ? "Watching · push + photo" : "Alerts when you're away"))
                    ActivityRow(symbol: "pawprint.fill", tint: Theme.ember, title: "Cats",
                                detail: Self.seen(camera.lastCat, never: camera.isAway ? "Saving clips" : "Clips when you're away"))
                    ActivityRow(symbol: "waveform", tint: Theme.rose, title: "Voice",
                                detail: "“I'm heading out” · “I'm back”")
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .panel(.coal)
            }
            .frame(width: 270)
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, Theme.pageVertical)
    }

    private static func seen(_ date: Date?, never: String) -> String {
        guard let date else { return never }
        return "Last seen " + date.formatted(.relative(presentation: .named))
    }
}

private struct CameraCard: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(AppState.self) private var appState
    @State private var frame: UIImage?
    @State private var frameTime: Date?
    @State private var askToLift = false
    @State private var showLive = false

    var body: some View {
        let camera = connection.camera
        let privateNow = camera.privacy == true
        ZStack(alignment: .topLeading) {
            Theme.coal
            if privateNow {
                PrivacyShield(lensOff: camera.lensOff == true)
            } else if let frame {
                Image(uiImage: frame)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: connection.isConnected ? "video" : "video.slash")
                        .font(.system(size: 34, weight: .ultraLight))
                        .symbolEffect(.pulse, isActive: connection.isConnected)
                    Text(connection.isConnected ? "Connecting to the camera…" : "Brain offline")
                        .font(.astra(size: 13))
                    Spacer()
                }
                .foregroundStyle(Theme.ink.opacity(0.7))
                .frame(maxWidth: .infinity)
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(privateNow ? Theme.sage : !camera.online ? Theme.ink.opacity(0.7) : camera.isAway ? Color.red : Theme.ember)
                    .frame(width: 7, height: 7)
                    .symbolEffect(.pulse, isActive: camera.isAway)
                Text(privateNow ? "Private · Tapo C200" : !camera.online ? "Tapo C200 · Offline"
                     : camera.isAway ? "Watching · Tapo C200" : "Tapo C200 · Privacy off")
                    .font(.astra(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frosted(in: .capsule)
            .padding(14)

            // Watch live: bottom-right.
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button {
                        if camera.isAway || camera.privacy == false { openLive() } else { askToLift = true }
                    } label: {
                        Label("Watch live", systemImage: "play.fill")
                            .font(.astra(size: 13, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 9)
                    }
                    .buttonStyle(.plain)
                    .frosted(in: .capsule, interactive: true)
                    .padding(14)
                }
            }
        }
        .foregroundStyle(Theme.ink)
        .environment(\.colorScheme, .dark)      // light text on the dark picture
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 34))
        .onTapGesture {
            if camera.isAway || camera.privacy == false { openLive() } else { askToLift = true }
        }
        .animation(.smooth, value: frame == nil)
        .animation(.smooth, value: camera.privacy)
        .alert("Turn off privacy mode?", isPresented: $askToLift) {
            Button("Turn off and watch") { openLive() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The camera will be able to see while you watch live. Privacy mode turns back on when you close the live view (or after 15 minutes).")
        }
        .fullScreenCover(isPresented: $showLive, onDismiss: { connection.setCameraLive(false) }) {
            LiveCameraView { showLive = false }
        }
        .task(id: appState.visiblePage == .alerts && !privateNow) {
            // Fresh stills only while this page is on screen and the camera can see.
            guard appState.visiblePage == .alerts, !privateNow else { frame = nil; return }
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private func openLive() {
        connection.setCameraLive(true)
        showLive = true
    }

    private func refresh() async {
        guard connection.isConnected, let url = connection.cameraFrameURL else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "GET"
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let image = UIImage(data: data) else {
            // Keep the last picture for a bit; drop it if the camera stays away.
            if let frameTime, Date().timeIntervalSince(frameTime) > 15 { frame = nil }
            return
        }
        frame = image
        frameTime = Date()
    }
}

/// What the card shows while the camera's privacy mode is on.
private struct PrivacyShield: View {
    let lensOff: Bool

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "eye.slash.fill")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.sage)
            Text(lensOff ? "Privacy mode on" : "Camera cut off")
                .font(.astra(size: 16, weight: .semibold))
            Text((lensOff ? "The lens is off and the camera is cut off from the network."
                          : "Nothing it sees can leave the camera: no Tapo app, no cloud, no stream.")
                 + "\nIt opens when you say “I'm heading out”.")
                .font(.astra(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.ink.opacity(0.7))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ModeSwitch: View {
    @Binding var mode: HomeMode

    var body: some View {
        HStack(spacing: 4) {
            ForEach(HomeMode.allCases, id: \.self) { m in
                Choice(title: m.rawValue, symbol: m.symbol, chosen: mode == m, size: 15, height: 42) {
                    withAnimation(.smooth(duration: 0.35)) { mode = m }
                }
            }
        }
        .padding(5)
        .frosted(in: .capsule)
        .sensoryFeedback(.selection, trigger: mode)
    }
}

private struct ActivityRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(Circle().fill(.white.opacity(0.1)))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(Theme.ink).font(.astra(size: 14, weight: .semibold))
                Text(detail).font(.astra(size: 11)).foregroundStyle(Theme.ink.opacity(0.7))
            }
        }
    }
}
