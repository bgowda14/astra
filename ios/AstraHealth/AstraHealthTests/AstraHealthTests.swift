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

    func testAstrasAnswerAndItsReasons() throws {
        let estimate = try AstraClient.parse(Data(#"{"ok":true,"estimate":\#(good)}"#.utf8), status: 200)
        XCTAssertEqual(estimate.macros.calories, 520)
        XCTAssertEqual(estimate.questions, ["Ghee?", "Sugar?"])
        XCTAssertThrowsError(try AstraClient.parse(Data(#"{"ok":false,"error":"Try again."}"#.utf8), status: 502)) {
            XCTAssertEqual($0 as? EstimateError, .astra("Try again."))
        }
        XCTAssertThrowsError(try AstraClient.parse(Data("{}".utf8), status: 200))
    }

    func testSpeechThatStartsOverKeepsWhatCameBefore() {
        XCTAssertTrue(Listener.startedOver("and", after: "two parathas", gap: 1.5))
        XCTAssertFalse(Listener.startedOver("two parathas and a chai", after: "two parathas", gap: 1.5))
        XCTAssertFalse(Listener.startedOver("to paratha", after: "two parathas", gap: 0.2))   // just a correction
        XCTAssertFalse(Listener.startedOver("two parathas", after: "to parathas", gap: 2))      // also a correction
        XCTAssertFalse(Listener.startedOver("two", after: "to", gap: 2, isLast: true))
        XCTAssertTrue(Listener.startedOver("and three eggs", after: "two parathas and a chai", gap: 1.5))
        XCTAssertFalse(Listener.startedOver("two", after: "", gap: 5))
    }

    func testPromptCarriesCorrections() {
        let followUp = FollowUp(name: "Paratha", macros: Macros(calories: 260), answers: [],
                                corrections: ["it was three", "no butter"], openQuestions: ["Was there butter?"])
        let text = EstimatePrompt.userText(library: [], followUp: followUp)
        XCTAssertTrue(text.contains("- it was three\n- no butter"))
        XCTAssertTrue(text.contains("- Was there butter?"))
        XCTAssertFalse(text.contains("My answers"))
        // Its own guess must not look like the user's numbers, or it never changes them.
        XCTAssertTrue(text.contains("not my numbers"))
        let edited = FollowUp(name: "Paratha", macros: Macros(calories: 300), isEdited: true, answers: [])
        XCTAssertTrue(EstimatePrompt.userText(library: [], followUp: edited).contains("Keep what I typed"))
    }

    func testMeasuringComesBeforeTheNumbers() throws {
        let fields = try XCTUnwrap(EstimatePrompt.schema["properties"] as? [String: Any])
        XCTAssertEqual(fields.keys.min(), "analysis")
    }

    func testFoodsAreGroupedIntoMeals() {
        func at(_ hour: Int) -> Date { Calendar.current.date(bySettingHour: hour, minute: 52, second: 0, of: .now)! }
        XCTAssertEqual([4, 5, 10, 11, 15, 16, 18, 23].map { Meal.at(at($0)) },
                       [.dinner, .breakfast, .breakfast, .lunch, .lunch, .snacks, .dinner, .dinner])
        let rice = MealEntry(date: at(20), name: "Rice", macros: Macros(calories: 200), count: 2)
        let sambar = MealEntry(date: at(19), name: "Sambar", macros: Macros(calories: 150))
        let coffee = MealEntry(date: at(20), name: "Iced coffee", macros: Macros(calories: 290), meal: .snacks)
        let groups = MealGroup.list(from: [rice, coffee, sambar])
        XCTAssertEqual(groups.map(\.meal), [.dinner, .snacks])
        XCTAssertEqual(groups[0].entries.map(\.name), ["Sambar", "Rice"])
        XCTAssertEqual(groups[0].total.calories, 550)
        XCTAssertEqual(coffee.payload.meal, "snacks")
        XCTAssertNil(rice.payload.meal)
    }

    func testPercentOfTheGoal() {
        XCTAssertEqual(GoalPercent.text(36, of: 150), "24%")
        XCTAssertEqual(GoalPercent.text(180, of: 150), "120%")
        XCTAssertEqual(GoalPercent.text(36, of: 0), "–")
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
        let container = try ModelContainer(for: MealEntry.self, LibraryFood.self, DailyGoals.self, Removal.self,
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

@MainActor
final class DashboardTests: XCTestCase {
    func testAWeekHasSevenDaysAndAveragesOnlyLoggedOnes() {
        let week = Period(.week, around: .now)
        XCTAssertEqual(week.days.count, 7)
        XCTAssertTrue(week.range.contains(.now))
        let eaten = [MealEntry(date: week.days[1], name: "Dal", macros: Macros(calories: 300, protein: 10), count: 2),
                     MealEntry(date: week.days[1].addingTimeInterval(3600), name: "Rice", macros: Macros(calories: 200)),
                     MealEntry(date: week.days[3], name: "Eggs", macros: Macros(calories: 200, protein: 20)),
                     MealEntry(date: week.range.upperBound, name: "Next week", macros: Macros(calories: 999))]
        let days = DayTotal.list(for: week, from: eaten)
        XCTAssertEqual(days.map(\.meals), [0, 2, 0, 1, 0, 0, 0])
        XCTAssertEqual(DayTotal.average(days), Macros(calories: 500, protein: 20))
        XCTAssertEqual(DayTotal.average([]), Macros())
    }

    func testDistanceToGoal() {
        XCTAssertEqual(GoalMeter.distance(96, to: 150, unit: "g"), "54 g left")
        XCTAssertEqual(GoalMeter.distance(160, to: 150, unit: "g"), "10 g over")
        XCTAssertEqual(GoalMeter.distance(76.5, to: 150, unit: "g", isAverage: true), "73 g under")
        XCTAssertEqual(76.5.whole, "77")
        XCTAssertEqual(GoalMeter.distance(149.8, to: 150, unit: "g"), "Goal reached")
    }
}

/// Answers the app's sync requests from a list, and keeps what was sent.
private final class FakeAstra: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var replies: [String] = []
    nonisolated(unsafe) static var sent: [[String: Any]] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(buffer, count: n) }
        }
        Self.sent.append((try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:])
        guard !Self.replies.isEmpty else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.replies.removeFirst().utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class SyncTests: XCTestCase {
    private var container: ModelContainer!
    private var syncer: Syncer!
    private var context: ModelContext { container.mainContext }

    override func setUp() async throws {
        container = try ModelContainer(for: MealEntry.self, LibraryFood.self, DailyGoals.self, Removal.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let setup = URLSessionConfiguration.ephemeral
        setup.protocolClasses = [FakeAstra.self]
        let store = UserDefaults(suiteName: "SyncTests")!
        store.removePersistentDomain(forName: "SyncTests")
        syncer = Syncer(server: URL(string: "http://astra.test"), session: URLSession(configuration: setup), store: store)
        syncer.use(context)
        FakeAstra.replies = []
        FakeAstra.sent = []
    }

    private func entries() throws -> [MealEntry] { try context.fetch(FetchDescriptor<MealEntry>()) }
    private func changes(_ index: Int) -> [[String: Any]] { FakeAstra.sent[index]["changes"] as? [[String: Any]] ?? [] }

    func testChangesWaitUntilAstraAnswersAndDeletionsAreSent() async throws {
        let meal = MealEntry(name: "Paratha", macros: Macros(calories: 260))
        context.insert(meal)
        context.commit()
        await syncer.sync()
        XCTAssertNotNil(syncer.problem)
        XCTAssertTrue(meal.needsSync)

        FakeAstra.replies = [#"{"ok":true,"reset":false,"rev":1,"changes":[]}"#]
        await syncer.sync()
        XCTAssertNil(syncer.problem)
        XCTAssertFalse(meal.needsSync)
        XCTAssertEqual(changes(1).first?["kind"] as? String, "entry")

        let id = meal.syncID
        context.delete(meal)
        context.commit()
        FakeAstra.replies = [#"{"ok":true,"reset":false,"rev":2,"changes":[]}"#]
        await syncer.sync()
        XCTAssertEqual(FakeAstra.sent[2]["since"] as? Int, 1)
        XCTAssertEqual(changes(2).first?["id"] as? String, id)
        XCTAssertEqual(changes(2).first?["deleted"] as? Bool, true)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Removal>()).isEmpty)
    }

    func testAstrasChangesArrive() async throws {
        let id = UUID().uuidString.lowercased()
        let data = #"{"name":"Samosa","calories":250,"protein":4,"carbs":24,"fat":15,"at":1798700000.5,"count":2,"note":"","food_id":null,"is_counter":false}"#
        let entry = #"{"kind":"entry","id":"\#(id)","updated":1798700001.5,"deleted":false,"data":\#(data)}"#
        let goals = #"{"kind":"goals","id":"goals","updated":1798700001,"deleted":false,"data":{"calories":0,"protein":150,"carbs":0,"fat":0}}"#
        FakeAstra.replies = [
            #"{"ok":true,"reset":false,"rev":2,"changes":[\#(entry),\#(goals)]}"#,
            #"{"ok":true,"reset":false,"rev":3,"changes":[\#(entry.replacingOccurrences(of: #""deleted":false"#, with: #""deleted":true"#))]}"#,
        ]
        await syncer.sync()
        XCTAssertEqual(try entries().first?.total.calories, 500)
        XCTAssertEqual(try entries().first?.needsSync, false)
        XCTAssertEqual(try context.fetch(FetchDescriptor<DailyGoals>()).first?.macros.protein, 150)
        await syncer.sync()
        XCTAssertTrue(try entries().isEmpty)
        XCTAssertTrue(changes(1).isEmpty, "what came from Astra isn't sent back")
        XCTAssertTrue(try context.fetch(FetchDescriptor<Removal>()).isEmpty)
    }

    func testEverythingIsSentAgainAfterAstraWasRestored() async throws {
        context.insert(LibraryFood(name: "Shake", macros: Macros(calories: 200)))
        context.commit()
        FakeAstra.replies = [#"{"ok":true,"reset":false,"rev":9,"changes":[]}"#]
        await syncer.sync()
        FakeAstra.replies = [#"{"ok":true,"reset":true,"rev":0,"changes":[]}"#, #"{"ok":true,"reset":false,"rev":1,"changes":[]}"#]
        await syncer.sync()
        XCTAssertEqual(FakeAstra.sent.last?["since"] as? Int, 0)
        XCTAssertEqual(changes(2).first?["kind"] as? String, "food")
    }
}
