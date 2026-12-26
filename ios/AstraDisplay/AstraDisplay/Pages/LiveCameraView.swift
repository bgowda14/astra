import SwiftUI
import WebKit

/// Full-screen live camera. Waits until the camera is really open, then plays
/// the stream relayed by astra-core (about half a second behind).
struct LiveCameraView: View {
    @Environment(ConnectionManager.self) private var connection
    let onClose: () -> Void

    /// What the player page reported: nil = still starting, "playing", or a problem.
    @State private var playerStatus: String?
    /// Bumped by "Try again" to restart the request and the player.
    @State private var attempt = 0
    /// Nothing happened for a while: offer to try again instead of spinning forever.
    @State private var stuck = false

    var body: some View {
        let camera = connection.camera
        let open = camera.privacy == false
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if open, let url = connection.cameraLiveURL {
                LivePlayer(url: url) { playerStatus = $0 }
                    .id(attempt)
                    .ignoresSafeArea()
            }
            if playerStatus != "playing" {
                status(camera: camera, open: open)
            }

            HStack(spacing: 10) {
                Label("LIVE", systemImage: "dot.radiowaves.left.and.right")
                    .font(.astra(size: 12, weight: .bold))
                    .foregroundStyle(playerStatus == "playing" ? .red : Theme.ink.opacity(0.7))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frosted(in: .capsule)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .frosted(in: .circle, interactive: true)
                .accessibilityLabel("Close live view")
            }
            .padding(20)
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task(id: attempt) {
            stuck = false
            try? await Task.sleep(for: .seconds(15))
            if playerStatus != "playing" { stuck = true }
        }
    }

    @ViewBuilder
    private func status(camera: ConnectionManager.CameraState, open: Bool) -> some View {
        VStack(spacing: 12) {
            if let problem = problem(camera: camera) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28)).foregroundStyle(Theme.ember)
                Text("Couldn't open the camera")
                    .font(.astra(size: 15, weight: .semibold))
                Text(problem)
                    .font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.8))
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
                retryButton
            } else {
                ProgressView().tint(Theme.ink)
                Text(waitingText(open: open))
                    .font(.astra(size: 15, weight: .medium))
            }
        }
        .foregroundStyle(Theme.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func problem(camera: ConnectionManager.CameraState) -> String? {
        if !camera.privacyError.isEmpty { return camera.privacyError }
        if let s = playerStatus, s != "playing" { return s }
        if stuck {
            return connection.isConnected
                ? "Astra didn't open it in time."
                : "Astra isn't connected right now."
        }
        return nil
    }

    private func waitingText(open: Bool) -> String {
        if !connection.isConnected { return "Waiting for Astra to reconnect…" }
        return open ? "Starting the video…" : "Opening the camera…"
    }

    private var retryButton: some View {
        Button {
            playerStatus = nil
            connection.setCameraLive(true)
            attempt += 1
        } label: {
            Text("Try again")
                .font(.astra(size: 14, weight: .semibold))
                .padding(.horizontal, 18).padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .frosted(in: .capsule, interactive: true)
        .padding(.top, 4)
    }
}

/// go2rtc's player page in a web view (MSE video over WebSocket). Reports back
/// when the video is really playing, or why it can't.
private struct LivePlayer: UIViewRepresentable {
    let url: URL
    let onStatus: (String) -> Void

    /// Watches the page's <video>: "playing" once frames show, or a problem.
    private static let probe = """
    (function () {
      function say(s) { try { window.webkit.messageHandlers.live.postMessage(s); } catch (e) {} }
      if (!('MediaSource' in window) && !('ManagedMediaSource' in window)) {
        say('This phone can\\'t play the live stream here.'); return;
      }
      var style = document.createElement('style');
      style.textContent = 'video::-webkit-media-controls{display:none!important}';
      document.head.appendChild(style);
      document.addEventListener('playing', function (e) {
        if (e.target && e.target.tagName === 'VIDEO') e.target.controls = false;   // live feed: no scrubber
        say('playing');
      }, true);
      document.addEventListener('error', function (e) {
        if (e.target && e.target.tagName === 'VIDEO') say('The video stopped with an error.');
      }, true);
    })();
    """

    func makeCoordinator() -> Coordinator { Coordinator(onStatus: onStatus) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "live")
        config.userContentController.addUserScript(
            WKUserScript(source: Self.probe, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "live")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let onStatus: (String) -> Void
        init(onStatus: @escaping (String) -> Void) { self.onStatus = onStatus }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let s = message.body as? String { onStatus(s) }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onStatus("The live page didn't load (\(error.localizedDescription)).")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onStatus("The live page didn't load (\(error.localizedDescription)).")
        }
    }
}
