import SwiftUI

enum HomeMode: String, CaseIterable {
    case home = "Home", away = "Away"
    var symbol: String { self == .home ? "house.fill" : "figure.walk.departure" }
}

struct HomePage: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let camera = connection.camera
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .bottom) {
                    PageHeader(title: "Home", subtitle: "Security · Cats")
                    Spacer()
                    TVRemoteButton()
                }
                CameraCard()
            }

            VStack(alignment: .leading, spacing: 14) {
                ModeSwitch(mode: Binding(
                    get: { camera.isAway ? .away : .home },
                    set: { connection.setCameraMode(away: $0 == .away) }))
                    .padding(.top, 50)

                GlassCard(cornerRadius: 24, padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel(text: "Activity", symbol: "bell.badge")
                        ActivityRow(symbol: "person.fill.viewfinder", tint: Theme.magenta, title: "People while away",
                                    detail: Self.seen(camera.lastPerson, never: camera.isAway ? "Watching · push + photo" : "Alerts when you're away"))
                        ActivityRow(symbol: "pawprint.fill", tint: Theme.amber, title: "Cats",
                                    detail: Self.seen(camera.lastCat, never: camera.isAway ? "Saving clips" : "Clips when you're away"))
                        ActivityRow(symbol: "waveform", tint: Theme.cyan, title: "Voice",
                                    detail: "“I'm heading out” · “I'm back”")
                    }
                }
            }
            .frame(width: 280)
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, 24)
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
            RoundedRectangle(cornerRadius: 28)
                .fill(LinearGradient(colors: [Color(white: 0.08), Color(white: 0.02)],
                                     startPoint: .top, endPoint: .bottom))
            if privateNow {
                PrivacyShield(lensOff: camera.lensOff == true)
            } else if let frame {
                Image(uiImage: frame)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 28))
                    .transition(.opacity)
            } else {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: connection.isConnected ? "video" : "video.slash")
                        .font(.system(size: 34, weight: .ultraLight))
                        .symbolEffect(.pulse, isActive: connection.isConnected)
                    Text(connection.isConnected ? "Connecting to the camera…" : "Brain offline")
                        .font(.system(size: 13))
                    Spacer()
                }
                .foregroundStyle(.white.opacity(0.4))
                .frame(maxWidth: .infinity)
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(privateNow ? Theme.mint : !camera.online ? .white.opacity(0.3) : camera.isAway ? Color.red : Theme.amber)
                    .frame(width: 7, height: 7)
                    .symbolEffect(.pulse, isActive: camera.isAway)
                Text(privateNow ? "PRIVATE · Tapo C200" : !camera.online ? "Tapo C200 · Offline"
                     : camera.isAway ? "WATCHING · Tapo C200" : "Tapo C200 · Privacy off")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(1)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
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
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 9)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(14)
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.08)))
        .frame(maxWidth: .infinity)
        .frame(height: 250)
        .contentShape(RoundedRectangle(cornerRadius: 28))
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
                .foregroundStyle(Theme.mint)
            Text(lensOff ? "Privacy mode on" : "Camera cut off")
                .font(.system(size: 16, weight: .semibold))
            Text((lensOff ? "The lens is off and the camera is cut off from the network."
                          : "Nothing it sees can leave the camera: no Tapo app, no cloud, no stream.")
                 + "\nIt opens when you say “I'm heading out”.")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.5))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ModeSwitch: View {
    @Binding var mode: HomeMode
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 4) {
            ForEach(HomeMode.allCases, id: \.self) { m in
                Button {
                    withAnimation(.smooth(duration: 0.35)) { mode = m }
                } label: {
                    Label(m.rawValue, systemImage: m.symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(mode == m ? .black : .white.opacity(0.7))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background {
                            if mode == m {
                                Capsule().fill(m == .home ? Theme.mint : Theme.amber)
                                    .matchedGeometryEffect(id: "pill", in: ns)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .glassEffect(.regular, in: .capsule)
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
                .background(Circle().fill(tint.opacity(0.15)))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
            }
        }
    }
}
