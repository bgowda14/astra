import AVFoundation
import MediaPlayer
import SwiftUI

/// This phone's own volume. Spotify can't change an iPhone's volume remotely,
/// so on the display phone (where the music plays) Astra sets it here, through
/// the system's volume control, which is the only way iOS allows it.
@MainActor
@Observable
final class SystemVolume {
    static let shared = SystemVolume()

    /// The home display (iPhone 12 Pro Max) plays the music; other phones only
    /// remote-control it, so they don't show a volume slider.
    static let isDisplayPhone: Bool = {
        if ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] != nil { return true }
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return model == "iPhone13,4"
    }()

    private(set) var level: Double = Double(AVAudioSession.sharedInstance().outputVolume)
    fileprivate weak var slider: UISlider?
    private var observation: NSKeyValueObservation?

    private init() {
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { _, change in
            guard let v = change.newValue else { return }
            Task { @MainActor in SystemVolume.shared.level = Double(v) }
        }
    }

    /// 0...1
    func set(_ value: Double) {
        let v = Float(min(max(value, 0), 1))
        level = Double(v)
        slider?.setValue(v, animated: false)
        slider?.sendActions(for: .valueChanged)
    }

    func change(by delta: Double) { set(level + delta) }
}

/// The invisible system volume control SystemVolume drives. Keeping it on
/// screen also stops iOS from flashing its own volume pop-up.
struct HiddenVolumeControl: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        DispatchQueue.main.async {
            SystemVolume.shared.slider = view.subviews.compactMap { $0 as? UISlider }.first
        }
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {
        if SystemVolume.shared.slider == nil {
            SystemVolume.shared.slider = view.subviews.compactMap { $0 as? UISlider }.first
        }
    }
}
