// Copied from ios/AstraDisplay/AstraDisplay/Core/LocalAssistant.swift (ConnectionManager -> Connection); keep the two in step.
import Foundation

/// What Astra does with something you said.
enum AssistantReply {
    /// End the conversation quietly ("stop", "never mind").
    case end
    /// Answer right away in the phone's own voice (the server is unreachable).
    case say(String)
    /// The answer streams in from the brain, in Astra's voice.
    case stream(AsyncThrowingStream<BrainEvent, Error>)
}

/// Routes each command: quick things (lights, time, date) are worked out on
/// the phone instantly and work offline; everything else goes to Gemini on
/// astra-core. Either way, when the server is reachable it adds the right
/// title ("sir"/"ma'am", from your voice) and speaks in Astra's voice.
@MainActor
final class Brain {
    private let local: LocalAssistant
    private let connection: Connection

    init(lights: LightsStore, connection: Connection) {
        local = LocalAssistant(lights: lights)
        self.connection = connection
    }

    func respond(to text: String, voice: Data) -> AssistantReply {
        switch local.answer(text) {
        case .end:
            return .end
        case .say(let reply):
            return connection.isConnected ? .stream(connection.speak(reply, voice: voice, heard: text)) : .say(reply)
        case .unknown:
            return .stream(connection.ask(text, voice: voice))
        }
    }
}

/// Fast, offline answers handled right on the phone.
@MainActor
final class LocalAssistant {
    enum Answer { case end, say(String), unknown }

    private let lights: LightsStore
    /// The last command was about the lights, so "make them purple" or
    /// "turn it off" refers to them.
    private var talkingAboutLights = false

    init(lights: LightsStore) {
        self.lights = lights
    }

    func answer(_ raw: String) -> Answer {
        let text = raw.lowercased()
        let words = Set(text.split { !$0.isLetter && $0 != "'" }.map(String.init))

        // Anything about the TV belongs to the server, even right after a lights
        // command ("pause it on the TV" must not mean "lights on").
        if !words.isDisjoint(with: ["tv", "television", "telly"]),
           words.isDisjoint(with: ["light", "lights", "lamp", "lamps", "bulb", "bulbs"]) {
            talkingAboutLights = false
            return .unknown
        }

        // TV light sync ("sync my lights with the TV", "stop syncing lights",
        // "turn on light sync") is the server's, even though it names the lights.
        if !words.isDisjoint(with: ["sync", "synch", "syncing", "synching", "synced", "unsync", "desync", "ambilight"]) {
            talkingAboutLights = false
            return .unknown
        }

        // Ending the conversation (only short phrases, so "stop the music
        // and tell me a joke" still goes to the brain).
        let stops: Set = ["stop", "cancel", "nevermind", "bye", "goodbye", "nothing"]
        if words.count <= 3, !words.isDisjoint(with: stops) || text.contains("never mind") || text.contains("that's all") {
            return .end
        }

        // Memory commands ("remind me to turn the lights off at 9") belong to the server.
        if !words.isDisjoint(with: ["remind", "remember", "forget", "note", "reminder", "reminders"]) {
            return .unknown
        }

        if let reply = lightsCommand(text, words) {
            talkingAboutLights = true
            return .say(reply)
        }
        talkingAboutLights = false

        let timeQuestions = ["what time is it", "what's the time", "what is the time", "tell me the time", "time is it"]
        if timeQuestions.contains(where: text.contains) || text == "time" {
            return .say("It's \(Date().formatted(date: .omitted, time: .shortened)).")
        }
        let dateQuestions = ["what's the date", "what is the date", "what day is it", "what's today", "what is today", "today's date"]
        if dateQuestions.contains(where: text.contains) {
            return .say("Today is \(Date().formatted(.dateTime.weekday(.wide).month(.wide).day())).")
        }
        if words.count <= 3, !words.isDisjoint(with: ["thanks", "thank"]) {
            return .say("Anytime.")
        }
        if words.isSubset(of: ["hey", "hi", "hello", "yo", "there", "astra"]) {
            return .say("Hey. What can I do for you?")
        }
        return .unknown
    }

    /// Words a command for every light is made of. Anything else ("Fado", "one",
    /// "except", "bedroom") may mean a single bulb, which only the server can pick out.
    private static let allLightsWords: Set<String> = [
        "hey", "ok", "okay", "astra", "please", "can", "could", "would", "you", "now", "back",
        "turn", "switch", "put", "set", "make", "change", "go", "to", "a", "bit", "little", "more",
        "the", "my", "our", "all", "both", "of", "them", "they", "those", "it",
        "lights", "lamps", "bulbs", "lighting", "brightness", "mode", "mood", "scene",
        "on", "off", "up", "down", "dim", "dimmer", "bright", "brighter", "full",
        "red", "orange", "yellow", "green", "blue", "purple", "pink", "white",
        "cozy", "movie", "focus", "daylight",
    ]

    private func lightsCommand(_ text: String, _ words: Set<String>) -> String? {
        // The phone only switches every light at once, so a command that might
        // be about one bulb ("bulb 1", "the lamp", "Fado light") goes to the server.
        guard words.isSubset(of: Self.allLightsWords), !text.contains(where: \.isNumber),
              !lights.bulbs.contains(where: { text.contains($0.name.lowercased()) }) else { return nil }
        let namesLights = !words.isDisjoint(with: ["light", "lights", "lamp", "lamps", "bulb", "bulbs", "lighting"])
        // "Movie mode" or "cozy lights" — but not "help me focus".
        // "Movie mode", "cozy lights", or just "back to cozy" right after a
        // lights command — but not "help me focus".
        let followUp = talkingAboutLights && words.count <= 8
        let sceneWord = namesLights || followUp || !words.isDisjoint(with: ["mode", "mood", "scene"])
        for mood in LightMood.allCases where sceneWord && words.contains(mood.rawValue.lowercased()) {
            lights.apply(mood)
            return "\(mood.rawValue) mode."
        }

        let pronoun = !words.isDisjoint(with: ["them", "it", "they", "those"])
        guard namesLights || (talkingAboutLights && pronoun) else { return nil }
        // Long sentences about lights ("why do LED lights flicker?") are
        // questions for the brain, not commands.
        let question = !words.isDisjoint(with: ["why", "how", "what", "which", "should"])
        guard words.count <= 10, !question else { return nil }

        let colors: [(String, Double, Double)] = [
            ("red", 0.0, 1), ("orange", 0.07, 1), ("yellow", 0.15, 1), ("green", 0.33, 1),
            ("blue", 0.62, 1), ("purple", 0.78, 1), ("pink", 0.9, 0.7), ("white", 0.1, 0.05),
        ]
        if let (name, hue, saturation) = colors.first(where: { words.contains($0.0) }) {
            lights.setColor(hue: hue, saturation: saturation)
            return "Lights set to \(name)."
        }
        if words.contains("off") {
            lights.setAll(false)
            return "Lights off."
        }
        if words.contains("dim") || words.contains("dimmer") || words.contains("down") {
            lights.setAll(true)
            lights.setBrightness(0.2)
            return "Dimmed."
        }
        if words.contains("bright") || words.contains("brighter") || words.contains("up") || words.contains("full") {
            lights.setAll(true)
            lights.setBrightness(1)
            return "Full brightness."
        }
        if words.contains("on") {
            lights.setAll(true)
            return "Lights on."
        }
        return nil
    }
}
