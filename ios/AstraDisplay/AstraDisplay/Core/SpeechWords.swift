import Foundation

/// Words the speech recognizer should expect: home devices, plus the household's
/// names and the Tamil and Kannada song names astra-core sends when the phone connects. They
/// are kept, so they work after a restart and from the Action button too.
nonisolated enum SpeechWords {
    private static let key = "AstraSpeechWords"
    private static let always = ["Astra", "Hey Astra", "WiZ", "Tapo"]

    static var all: [String] {
        always + (UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func save(_ words: [String]) {
        guard !words.isEmpty else { return }
        UserDefaults.standard.set(words, forKey: key)
    }
}
