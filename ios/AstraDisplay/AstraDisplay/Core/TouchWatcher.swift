import SwiftUI
import UIKit

/// Notices every touch on the window without ever taking part in it, so
/// buttons, scrolling and swipes behave exactly as if it weren't there.
/// (A SwiftUI DragGesture(minimumDistance: 0) on the root blocks taps on iOS 26.)
struct TouchWatcher: UIViewRepresentable {
    let onTouch: @MainActor () -> Void

    func makeUIView(context: Context) -> WatcherView {
        let view = WatcherView()
        view.onTouch = onTouch
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: WatcherView, context: Context) {
        view.onTouch = onTouch
    }

    final class WatcherView: UIView {
        var onTouch: (@MainActor () -> Void)?
        private var observer: TouchObserver?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, observer == nil else { return }
            let observer = TouchObserver()
            observer.onTouch = { [weak self] in self?.onTouch?() }
            window.addGestureRecognizer(observer)
            self.observer = observer
        }
    }
}

/// Fails immediately after seeing a touch begin, so it never recognizes,
/// cancels or delays anything.
private final class TouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onTouch: (() -> Void)?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch?()
        state = .failed
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
