import ActivityKit

/// What the Dynamic Island shows while you talk to Astra from the Action button.
/// Compiled into both the app and its Island extension.
struct IslandAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Stage: String, Codable { case listening, thinking, speaking, done, failed }
        var stage: Stage
        /// What you said (shown above Astra's answer).
        var heard = ""
        var text: String
        /// How loud the mic is, 0...1, for the bars.
        var level = 0.0
    }
}
