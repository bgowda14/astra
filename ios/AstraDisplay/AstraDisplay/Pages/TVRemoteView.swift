import SwiftUI
import WebKit

/// Opens the TV remote from any page that shows it.
struct TVRemoteButton: View {
    @Environment(AppState.self) private var appState
    var size: CGFloat = 40

    var body: some View {
        Button {
            appState.showTVRemote = true
        } label: {
            Image(systemName: "appletvremote.gen4")
                .font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("TV remote")
    }
}

/// Full screen: the Couch TV phone remote, with a few big buttons beside it.
/// Done (or a swipe down on the top bar) goes back to where you were.
struct TVRemoteView: View {
    @Environment(ConnectionManager.self) private var connection
    let onClose: () -> Void

    @State private var page: URL?
    @State private var loaded = false
    @State private var failed = false
    @State private var attempt = 0
    @State private var pull: CGFloat = 0
    @State private var problem: String?
    @State private var pressing: CouchTV.Button?
    @State private var presses = 0

    var body: some View {
        VStack(spacing: 8) {
            header
            HStack(spacing: 18) {
                remote
                    .frame(maxWidth: 480, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                quickButtons
            }
            .padding(.bottom, 6)
            Text(problem ?? " ")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.amber)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: pull)
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .sensoryFeedback(.impact(weight: .light), trigger: presses)
        .task(id: attempt) { await open() }
    }

    private var header: some View {
        ZStack {
            VStack(spacing: 5) {
                Capsule().fill(.white.opacity(0.3)).frame(width: 40, height: 5)
                SectionLabel(text: "TV remote", symbol: "tv")
            }
            HStack {
                Spacer()
                Button(action: onClose) {
                    Text("Done")
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .padding(.horizontal, 16)
        }
        .padding(.top, 8)
        .contentShape(Rectangle())
        // Only the top bar: swipes on the page itself scroll the page.
        .gesture(
            DragGesture(minimumDistance: 10)
                .onChanged { pull = max(0, $0.translation.height) }
                .onEnded { value in
                    if value.translation.height > 60 {
                        onClose()
                    } else {
                        withAnimation(.spring) { pull = 0 }
                    }
                })
    }

    @ViewBuilder
    private var remote: some View {
        ZStack {
            Color.white.opacity(0.04)
            // A slow page keeps loading behind the "can't reach" screen and shows if it arrives.
            if let page {
                RemotePage(url: page, onLoaded: { loaded = true; failed = false },
                           onFailed: { if !loaded { failed = true } })
                    .id(attempt)
                    .opacity(loaded ? 1 : 0)
            }
            if failed {
                VStack(spacing: 12) {
                    Image(systemName: "tv.slash")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(Theme.amber)
                    Text("Can't reach the TV remote")
                        .font(.system(size: 17, weight: .semibold))
                    Text("Check that the home laptop is on, and that this phone is on the home Wi-Fi or Tailscale.")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    Button {
                        attempt += 1
                    } label: {
                        Text("Retry")
                            .font(.system(size: 14, weight: .semibold))
                            .padding(.horizontal, 22).padding(.vertical, 10)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .padding()
            } else if !loaded {
                ProgressView().tint(.white)
            }
        }
    }

    private var quickButtons: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(0..<3, id: \.self) { row in
                GridRow {
                    ForEach(Array(CouchTV.Button.allCases[(row * 2)..<(row * 2 + 2)])) { button in
                        quickButton(button)
                    }
                }
            }
        }
    }

    private func quickButton(_ button: CouchTV.Button) -> some View {
        Button {
            press(button)
        } label: {
            Group {
                if pressing == button {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: button.symbol).font(.system(size: 20, weight: .medium))
                }
            }
            .foregroundStyle(button == .power ? Theme.nightRed : .white)
            .frame(width: 62, height: 62)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(button.label)
    }

    private func press(_ button: CouchTV.Button) {
        guard pressing == nil else { return }
        pressing = button
        presses += 1
        problem = nil
        Task {
            problem = await CouchTV.press(button) { connection.astraURL($0) }
            pressing = nil
        }
    }

    /// Finds the remote and gives it about five seconds to appear.
    private func open() async {
        page = nil
        loaded = false
        failed = false
        let started = ContinuousClock.now
        let found = await CouchTV.findRemote()
        guard !Task.isCancelled else { return }
        guard let found else {
            failed = true
            return
        }
        page = found
        // At least three seconds for the page itself, even if finding it was slow.
        let deadline = max(started + .seconds(5), ContinuousClock.now + .seconds(3))
        try? await Task.sleep(until: deadline, clock: .continuous)
        if !Task.isCancelled, !loaded { failed = true }
    }
}

/// The bridge's page in a web view that stays on that page's own server.
/// The default data store keeps its settings between openings.
private struct RemotePage: UIViewRepresentable {
    let url: URL
    let onLoaded: @MainActor () -> Void
    let onFailed: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(page: self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .black
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 8))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.page = self
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var page: RemotePage
        init(page: RemotePage) { self.page = page }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            // Links elsewhere (and ones asking for a new window) go nowhere.
            guard let frame = action.targetFrame else { return .cancel }
            if !frame.isMainFrame { return .allow }
            return action.request.url?.host() == page.url.host() ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            page.onLoaded()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        private func report(_ error: Error) {
            let e = error as NSError
            // A navigation we cancelled ourselves isn't a failure.
            if e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
            page.onFailed()
        }
    }
}
