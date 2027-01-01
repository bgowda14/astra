import SwiftData
import SwiftUI

/// What Claude made of a photo: wait, fix, answer, save.
struct ReviewPage: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \LibraryFood.name) private var foods: [LibraryFood]
    @Query(sort: \MealEntry.date, order: .reverse) private var eaten: [MealEntry]

    @Bindable var review: MealReview
    let onSaved: () -> Void

    @State private var showsSettings = false
    @State private var asksToUpdate = false
    @State private var meal = Meal.at(.now)
    /// Changes to start another attempt.
    @State private var attempt = 0
    @State private var refinement: Task<Void, Never>?
    @State private var listener = Listener()
    @State private var typed = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.gap) {
                    photo
                    switch review.phase {
                    case .estimating: waiting
                    case .failed(let error): failure(error)
                    case .ready: result
                    }
                }
                .padding(16)
            }
            .onBackdrop(keyboardDone: !isTyping)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if review.phase == .ready {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save() }.disabled(!canSave)
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .tint(Theme.rose)
        .task(id: attempt) {
            if review.phase != .ready { await review.start(library: knownFoods) }
        }
        .onDisappear {
            refinement?.cancel()
            listener.cancel()
        }
        .onChange(of: scenePhase) { if scenePhase == .background { listener.cancel() } }
        .sheet(isPresented: $showsSettings, onDismiss: { attempt += 1 }) { SettingsPage() }
        .askToUpdateFood($asksToUpdate, name: matchedFood?.name ?? "", to: perServing) { update in
            if update { matchedFood?.macros = perServing }
            store()
        }
    }

    private var knownFoods: [KnownFood] { foods.map { KnownFood(name: $0.name, macros: $0.macros) } }

    // MARK: Parts

    private var photo: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: 220)
            .overlay { Image(uiImage: review.photo).resizable().aspectRatio(contentMode: .fill) }
            .allowsHitTesting(false)
            .accessibilityElement()
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .accessibilityLabel("Your photo")
            .accessibilityAddTraits(.isImage)
    }

    private var waiting: some View {
        GlassCard {
            HStack(spacing: 14) {
                ProgressView().tint(Theme.ink)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Looking at your meal").font(.astra(size: 17, weight: .semibold))
                    Text("This can take a little while").font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.75))
                }
            }
        }
    }

    private func failure(_ error: EstimateError) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                Label("No estimate yet", systemImage: "exclamationmark.circle")
                    .font(.astra(size: 17, weight: .semibold))
                Text(error.localizedDescription).font(.astra(size: 15))
                if error.isAboutKey {
                    DropletButton(title: "Open Settings", symbol: "key.fill", height: 50) { showsSettings = true }
                } else {
                    DropletButton(title: "Try again", symbol: "arrow.clockwise", height: 50) { attempt += 1 }
                }
                Button("Type it in myself") { review.enterByHand() }
                    .font(.astra(size: 15, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    @ViewBuilder
    private var result: some View {
        if let estimate = review.estimate {
            GlassCard(cornerRadius: 24, padding: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        confidence(estimate.confidence)
                        Spacer()
                        if let matchedFood {
                            Label(servings == 1 ? matchedFood.name : "\(matchedFood.name) ×\(servings.tidy)", systemImage: "star.fill")
                                .font(.astra(size: 13, weight: .medium)).lineLimit(1)
                        }
                    }
                    if !review.note.isEmpty { Text(review.note).font(.astra(size: 14)) }
                }
            }
        }
        if review.estimate != nil { corrections }
        VStack(alignment: .leading, spacing: 10) {
            FoodFields(name: $review.name, macros: $review.macros)
            MealPicker(meal: $meal)
        }
        .padding(14)
        .panel(.paper)
        .disabled(review.isRefining)
        if !review.questions.isEmpty { questions }
        DropletButton(title: "Save meal", symbol: "checkmark", height: 58) { save() }
            .disabled(!canSave)
            .opacity(canSave ? 1 : 0.5)
            .padding(.top, 6)
    }

    private func confidence(_ level: Estimate.Confidence) -> some View {
        let (text, tint) = switch level {
        case .high: ("High confidence", Theme.sage)
        case .medium: ("Medium confidence", Theme.ember)
        case .low: ("Low confidence", Theme.alarm)
        }
        return HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 8, height: 8)
            Text(text).font(.astra(size: 13, weight: .medium))
        }
    }

    /// Say what the estimate got wrong.
    private var corrections: some View {
        GlassCard(cornerRadius: 24, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "Not right? Say what to change", symbol: "waveform", tint: Theme.ink)
                ForEach(Array(review.corrections.enumerated()), id: \.offset) { Text("“\($1)”").font(.astra(size: 14)) }
                if listener.isListening, !listener.text.isEmpty {
                    Text("“\(listener.text)”").font(.astra(size: 15, weight: .medium))
                }
                if review.isRefining {
                    HStack(spacing: 10) {
                        ProgressView().tint(Theme.ink)
                        Text("Estimating again").font(.astra(size: 15))
                    }
                }
                if let problem = listener.problem { ListenerTrouble(problem: problem) }
                if let error = review.refineError {
                    Text(error.localizedDescription).font(.astra(size: 13, weight: .medium))
                }
                SpeakField(listener: listener, typed: $typed, isTyping: $isTyping, hint: "“The plate is 8 inches wide”", isBusy: review.isRefining,
                           listen: listen, send: correct)
            }
        }
    }

    private func listen() {
        Task { await listener.start(expecting: FoodWords.mine(eaten: eaten, foods: foods)) { correct($0) } }
    }

    private func correct(_ said: String) {
        listener.cancel()
        refinement = Task {
            if await !review.refine(library: knownFoods, correction: said) { typed = said }   // ready to send again
        }
    }

    private var questions: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                SectionLabel(text: "Answer if you like, for a better estimate", symbol: "questionmark.circle", tint: Theme.ink)
                ForEach(Array(review.questions.enumerated()), id: \.offset) { index, question in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(question).font(.astra(size: 15, weight: .medium))
                        TextField("Your answer", text: $review.answers[index])
                            .font(.astra(size: 15))
                            .padding(.horizontal, 14).frame(height: 44)
                            .background(Theme.paper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .accessibilityLabel(question)
                    }
                }
                Button {
                    refinement = Task { await review.refine(library: knownFoods) }
                } label: {
                    HStack(spacing: 8) {
                        if review.isRefining { ProgressView().tint(Theme.onSolid) }
                        Text(review.isRefining ? "Estimating again" : "Estimate again")
                    }
                    .font(.astra(size: 15, weight: .medium))
                    .foregroundStyle(Theme.onSolid)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(Capsule().fill(Theme.solid))
                }
                .buttonStyle(Squish())
                .disabled(!review.hasAnswers || review.isRefining)
                .opacity(review.hasAnswers ? 1 : 0.5)
            }
            .disabled(review.isRefining)
        }
    }

    // MARK: Saving

    private var matchedFood: LibraryFood? {
        guard let name = review.estimate?.libraryMatch else { return nil }
        return foods.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    /// The photo may show two parathas; the library holds one.
    private var servings: Double {
        guard matchedFood != nil, let count = review.estimate?.libraryServings, count > 0 else { return 1 }
        return count
    }

    private var perServing: Macros { servings == 1 ? review.macros : (review.macros * (1 / servings)).rounded }

    private var canSave: Bool {
        !review.isRefining && !review.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() {
        guard canSave else { return }
        listener.cancel()
        if matchedFood != nil, review.wasCorrected { asksToUpdate = true } else { store() }
    }

    private func store() {
        context.insert(MealEntry(name: review.name.trimmingCharacters(in: .whitespacesAndNewlines), macros: perServing,
                                 count: servings, note: review.note, foodID: matchedFood?.id, meal: meal))
        context.commit()
        onSaved()
        dismiss()
    }
}
