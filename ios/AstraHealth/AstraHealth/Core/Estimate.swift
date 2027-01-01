import Foundation

/// What the AI model sends back about a meal photo.
struct Estimate: Codable, Equatable, Sendable {
    enum Confidence: String, Codable, Sendable { case low, medium, high }

    var description: String
    var calories: Double
    var proteinG: Double
    var carbsG: Double
    var fatG: Double
    var confidence: Confidence
    var note: String
    var questions: [String]
    /// Exact name of the My Foods item it recognised, if any, and how many servings are in the photo.
    var libraryMatch: String?
    var libraryServings: Double

    enum CodingKeys: String, CodingKey {
        case description, calories, confidence, note, questions
        case proteinG = "protein_g", carbsG = "carbs_g", fatG = "fat_g"
        case libraryMatch = "library_match", libraryServings = "library_servings"
    }

    var macros: Macros {
        Macros(calories: max(0, calories), protein: max(0, proteinG), carbs: max(0, carbsG), fat: max(0, fatG)).rounded
    }

    /// Two questions at most, whatever the model sent.
    var tidied: Estimate {
        var copy = self
        copy.questions = Array(questions.prefix(2))
        return copy
    }
}

/// A library food as told to the model.
struct KnownFood: Sendable {
    let name: String
    let macros: Macros
}

struct AnsweredQuestion: Sendable {
    let question: String
    let answer: String
}

/// The previous result plus what the user said about it.
struct FollowUp: Sendable {
    let name: String
    let macros: Macros
    /// The user typed over the estimate, so these are their numbers.
    var isEdited = false
    let answers: [AnsweredQuestion]
    /// What the user said was wrong, oldest first.
    var corrections: [String] = []
    /// Asked on screen and not answered yet; a spoken correction may answer them.
    var openQuestions: [String] = []
}

enum EstimatePrompt {
    static let system = """
        You estimate the nutrition of a meal from one photo, for a personal food diary. \
        Report totals for all the food and drink shown, as a person would eat it.

        Portion size: look for an object of known size next to the food (fork, spoon, credit card, coin, hand). \
        If there is one, use it to scale the portion and name it in the note. If there is none, assume a standard \
        serving, say so in the note, and set confidence to low.

        Sizes from the user: if they tell you a real size or amount (the plate is 8 inches across, the cup holds 300 ml, \
        the chicken was 150 g), that is the best reference there is and replaces any size you assumed. For a plate or \
        bowl, do this for each food and write it in analysis: the food's width and length as a share of the plate's \
        outer edge in the photo; its real width and length; its area, depth and weight; then its calories from the \
        weight. Trust this measurement even if the food turns out bigger or smaller than is usual, and don't pull it \
        back towards the earlier estimate or a standard serving. The same photo with a plate 1.5 times as wide means \
        about 2.25 times the food. \
        Name the size in the note with the weight you got. Confidence is then at least medium, and high if it is also \
        clear what the food is and nothing important is hidden.

        Known foods: the user may list foods they eat often, with values per serving. If the photo clearly shows one \
        of them, set library_match to its exact name, set library_servings to the number of servings shown, use the \
        saved values times that number, and start the note with "This looks like your <name>". A match gives reliable \
        numbers, so confidence may be medium or high even without a reference object. If nothing clearly matches, \
        set library_match to null and library_servings to 1.

        Questions: when something the photo cannot show would change the numbers a lot (sugar or syrup in a drink, \
        oil or butter in cooking, dressing), still give your best estimate and ask at most 2 short questions about it. \
        Otherwise return an empty list. Never ask again about something the user has already answered.

        analysis: how you got the portion and its weight, in a few short lines; the user doesn't see it. \
        description: a short name for the meal, under 60 characters. note: one line, under 140 characters. \
        If there is no food or drink in the photo, use the description "No food found", zeros and low confidence.
        """

    static func userText(library: [KnownFood], followUp: FollowUp?) -> String {
        var parts = ["Estimate this meal."]
        if !library.isEmpty {
            let lines = library.map { "- \($0.name): \(values($0.macros))" }
            parts.append("My known foods, per serving:\n" + lines.joined(separator: "\n"))
        }
        if let followUp {
            let lines = followUp.answers.map { "Q: \($0.question)\nA: \($0.answer)" }
            let soFar = "\(followUp.name), \(values(followUp.macros))"
            parts.append(followUp.isEdited
                ? "The estimate so far, with changes I typed in myself: \(soFar). Keep what I typed unless what I say below changes it."
                : "Your own estimate so far, which is only a guess and not my numbers: \(soFar).")
            if !lines.isEmpty { parts.append("My answers to your questions:\n" + lines.joined(separator: "\n")) }
            if !followUp.corrections.isEmpty {
                if !followUp.openQuestions.isEmpty {
                    parts.append("Your open questions, which I may be answering below:\n"
                        + followUp.openQuestions.map { "- \($0)" }.joined(separator: "\n"))
                }
                parts.append("What I said is wrong or missing, oldest first:\n"
                    + followUp.corrections.map { "- \($0)" }.joined(separator: "\n"))
                parts.append("""
                    I know what I ate, so my words win over how the photo looks. They come from speech recognition, \
                    so read odd words as the likely food. Change what they affect and keep the rest of the \
                    estimate; a size affects every amount it helps to measure. If I give numbers, use them exactly.
                    """)
            }
            parts.append("Estimate again with this taken into account.")
        }
        return parts.joined(separator: "\n\n")
    }

    private static func values(_ m: Macros) -> String {
        "\(m.calories.tidy) kcal, \(m.protein.tidy) g protein, \(m.carbs.tidy) g carbs, \(m.fat.tidy) g fat"
    }

    /// The JSON shape the model must answer in. It fills the fields in the order they are sent, which is
    /// alphabetical (`sortedKeys` in the clients), so `analysis` is written before the numbers that depend on it.
    static var schema: [String: Any] {
        let number = ["type": "number"], string = ["type": "string"]
        let properties: [String: Any] = [
            "analysis": string, "description": string, "calories": number, "protein_g": number, "carbs_g": number, "fat_g": number,
            "confidence": ["type": "string", "enum": ["low", "medium", "high"]],
            "note": string,
            "questions": ["type": "array", "items": string],
            "library_match": ["type": ["string", "null"]],
            "library_servings": number,
        ]
        return ["type": "object", "properties": properties,
                "required": properties.keys.sorted(), "additionalProperties": false]
    }
}

extension Double {
    /// "12" or "12.5", always with a dot.
    var tidy: String {
        let r = (self * 10).rounded() / 10
        return r == r.rounded() ? String(Int(r)) : String(r)
    }
}
