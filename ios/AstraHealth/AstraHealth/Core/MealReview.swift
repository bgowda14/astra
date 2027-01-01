import SwiftUI

/// One photo on its way to becoming an entry: get an estimate, let the user edit, ask again.
@MainActor @Observable
final class MealReview: Identifiable {
    enum Phase: Equatable { case estimating, failed(EstimateError), ready }

    nonisolated let id = UUID()
    let photo: UIImage
    private(set) var phase = Phase.estimating
    private(set) var estimate: Estimate?
    /// True while asking again with answers; the result stays on screen.
    private(set) var isRefining = false
    private(set) var refineError: EstimateError?

    // What the result screen edits.
    var name = ""
    var macros = Macros()
    var note = ""
    var answers = ["", ""]

    private var jpeg: Data?
    /// Everything answered so far, so a later round doesn't forget the first.
    private var answeredBefore: [AnsweredQuestion] = []
    /// What you said was wrong, in your words.
    private(set) var corrections: [String] = []

    init(photo: UIImage) { self.photo = photo }

    var questions: [String] { estimate?.questions ?? [] }

    var hasAnswers: Bool { !answered.isEmpty }

    private var answered: [AnsweredQuestion] {
        zip(questions, answers).compactMap { question, answer in
            let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            return answer.isEmpty ? nil : AnsweredQuestion(question: question, answer: answer)
        }
    }

    /// The numbers differ from the estimate.
    var wasCorrected: Bool { estimate.map { $0.macros != macros } ?? false }

    private var isEdited: Bool {
        wasCorrected || estimate.map { ($0.libraryMatch ?? $0.description) != name } ?? true
    }

    func start(library: [KnownFood]) async {
        phase = .estimating
        do {
            show(try await ask(library: library, followUp: nil))
            phase = .ready
        } catch let error as EstimateError {
            phase = .failed(error)
        } catch is CancellationError {
            // The screen was closed.
        } catch {
            phase = .failed(.server(error.localizedDescription))
        }
    }

    /// Asks again with your answers, and with `correction` if you said something was wrong. False if it failed.
    @discardableResult
    func refine(library: [KnownFood], correction: String? = nil) async -> Bool {
        guard hasAnswers || correction != nil, !isRefining else { return false }
        isRefining = true
        refineError = nil
        defer { isRefining = false }
        do {
            let allAnswers = answeredBefore + answered
            let allCorrections = corrections + [correction].compactMap { $0 }
            let open = questions.filter { question in !answered.contains { $0.question == question } }
            show(try await ask(library: library, followUp: FollowUp(
                name: name, macros: macros, isEdited: isEdited, answers: allAnswers, corrections: allCorrections, openQuestions: open)))
            (answeredBefore, corrections) = (allAnswers, allCorrections)
            return true
        } catch let error as EstimateError {
            refineError = error
        } catch is CancellationError {
        } catch {
            refineError = .server(error.localizedDescription)
        }
        return false
    }

    /// Skip the estimate and type the numbers in.
    func enterByHand() {
        estimate = nil
        phase = .ready
    }

    private func ask(library: [KnownFood], followUp: FollowUp?) async throws -> Estimate {
        if jpeg == nil { jpeg = await PhotoShrinker.jpeg(from: photo) }
        guard let jpeg else { throw EstimateError.unreadablePhoto }
        // Your own Anthropic key if there is one, otherwise Astra and its key.
        if Keychain.readKey() == nil, let server = Syncer.configuredServer {
            return try await AstraClient(server: server).estimate(photo: jpeg, library: library, followUp: followUp)
        }
        return try await ClaudeClient().estimate(photo: jpeg, library: library, followUp: followUp)
    }

    private func show(_ new: Estimate) {
        estimate = new
        name = new.libraryMatch ?? new.description
        macros = new.macros
        note = new.note
        answers = ["", ""]
    }
}
