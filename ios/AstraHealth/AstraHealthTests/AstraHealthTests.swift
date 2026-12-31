import SwiftData
import UIKit
import XCTest
@testable import AstraHealth

final class ClaudeReplyTests: XCTestCase {
    private func reply(_ text: String, stop: String = "end_turn") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "stop_reason": stop,
            "content": [["type": "thinking", "thinking": ""], ["type": "text", "text": text]],
        ])
    }
    private let good = """
        {"description":"Dal and rice","calories":520.4,"protein_g":18.26,"carbs_g":82,"fat_g":12,"confidence":"low",
        "note":"No reference object.","questions":["Ghee?","Sugar?","Extra?"],"library_match":null,"library_servings":1}
        """

    func testReadsAnEstimateAndKeepsTwoQuestions() throws {
        let estimate = try ClaudeClient.parse(try reply(good))
        XCTAssertEqual(estimate.description, "Dal and rice")
        XCTAssertEqual(estimate.macros, Macros(calories: 520, protein: 18.3, carbs: 82, fat: 12))
        XCTAssertEqual(estimate.confidence, .low)
        XCTAssertEqual(estimate.questions, ["Ghee?", "Sugar?"])
        XCTAssertNil(estimate.libraryMatch)
    }

    func testBadAnswersBecomeReadableErrors() throws {
        for (data, expected) in [
            (try reply("Sorry, I can't tell."), EstimateError.unreadableAnswer),
            (try reply(good, stop: "max_tokens"), .unreadableAnswer),
            (try reply("", stop: "refusal"), .declined),
            (Data("<html>".utf8), .unreadableAnswer),
        ] {
            XCTAssertThrowsError(try ClaudeClient.parse(data)) { XCTAssertEqual($0 as? EstimateError, expected) }
        }
    }

    func testServerFailures() {
        let credit = Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low"}}"#.utf8)
        XCTAssertEqual(ClaudeClient.failure(status: 400, data: credit), .noCredit)
        XCTAssertEqual(ClaudeClient.failure(status: 401, data: Data()), .badKey)
        XCTAssertEqual(ClaudeClient.failure(status: 529, data: Data()), .busy)
        XCTAssertEqual(ClaudeClient.failure(status: 404, data: Data()), .server("error 404"))
    }

    func testNoKeyIsReportedBeforeAnyRequest() async {
        do {
            _ = try await ClaudeClient(key: { nil }).estimate(photo: Data(), library: [])
            XCTFail("should have thrown")
        } catch { XCTAssertEqual(error as? EstimateError, .noKey) }
    }

    func testPromptCarriesLibraryAndAnswers() {
        let text = EstimatePrompt.userText(
            library: [KnownFood(name: "paratha", macros: Macros(calories: 260, protein: 5, carbs: 36, fat: 10.5))],
            followUp: FollowUp(name: "Coffee", macros: Macros(calories: 90), answers: [AnsweredQuestion(question: "Sugar?", answer: "Two spoons")]))
        XCTAssertTrue(text.contains("- paratha: 260 kcal, 5 g protein, 36 g carbs, 10.5 g fat"))
        XCTAssertTrue(text.contains("Q: Sugar?\nA: Two spoons"))
    }
}

final class PhotoShrinkerTests: XCTestCase {
    /// Noise is the hardest thing to compress.
    func testStaysUnderOneMegabyteAndKeepsShape() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 4000, height: 3000), format: format).image { context in
            for x in stride(from: 0, to: 4000, by: 8) {
                for y in stride(from: 0, to: 3000, by: 8) {
                    UIColor(hue: .random(in: 0...1), saturation: 1, brightness: .random(in: 0...1), alpha: 1).setFill()
                    context.fill(CGRect(x: x, y: y, width: 8, height: 8))
                }
            }
        }
        let shrunk = await PhotoShrinker.jpeg(from: photo)
        let data = try XCTUnwrap(shrunk)
        XCTAssertLessThanOrEqual(data.count, PhotoShrinker.maxBytes)
        let size = try XCTUnwrap(UIImage(data: data)).size
        XCTAssertLessThanOrEqual(max(size.width, size.height), PhotoShrinker.maxSide)
        XCTAssertEqual(size.width / size.height, 4.0 / 3, accuracy: 0.01)
    }
}

@MainActor
final class DiaryTests: XCTestCase {
    func testCounterKeepsOneEntryPerFood() throws {
        let container = try ModelContainer(for: MealEntry.self, LibraryFood.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let food = LibraryFood(name: "Protein shake", macros: Macros(calories: 200, protein: 30, carbs: 8, fat: 4))
        context.insert(food)
        func entries() throws -> [MealEntry] { try context.fetch(FetchDescriptor<MealEntry>()) }

        context.setTodayCount(1, of: food, existing: nil)
        context.setTodayCount(3, of: food, existing: try entries().first)
        XCTAssertEqual(try entries().count, 1)
        XCTAssertEqual(try entries().first?.total, Macros(calories: 600, protein: 90, carbs: 24, fat: 12))
        context.setTodayCount(0, of: food, existing: try entries().first)
        XCTAssertTrue(try entries().isEmpty)

        XCTAssertTrue(context.hasFood(named: "protein SHAKE"))
        XCTAssertFalse(context.hasFood(named: "protein shake", besides: food))
    }

    func testNumbersCanBeTypedWithACommaOrDot() {
        XCTAssertEqual(NumberField.read("12,5"), 12.5)
        XCTAssertEqual(NumberField.read("12.5"), 12.5)
        XCTAssertEqual(NumberField.read(""), 0)
        XCTAssertEqual(NumberField.read("-4"), 0)
    }
}
