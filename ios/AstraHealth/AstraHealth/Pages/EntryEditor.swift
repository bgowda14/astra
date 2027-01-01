import SwiftData
import SwiftUI

/// Changes a meal that is already in the diary.
struct EntryEditor: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var foods: [LibraryFood]
    let entry: MealEntry
    // Copies, because Astra may delete the meal while this is open.
    private let original: Macros
    private let note: String
    private let foodID: UUID?

    @State private var name: String
    @State private var macros: Macros
    @State private var count: Double
    @State private var meal: Meal
    @State private var asksToUpdate = false

    init(entry: MealEntry) {
        self.entry = entry
        original = entry.macros
        note = entry.note
        foodID = entry.foodID
        _name = State(initialValue: entry.name)
        _macros = State(initialValue: entry.macros)
        _count = State(initialValue: entry.count)
        _meal = State(initialValue: entry.meal)
    }

    private var food: LibraryFood? { foods.first { $0.id == foodID } }
    private var canSave: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && count > 0 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.gap) {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel(text: "One serving")
                        FoodFields(name: $name, macros: $macros)
                        NumberField(label: "Servings", unit: "×", value: $count)
                        MealPicker(meal: $meal)
                    }
                    .padding(14)
                    .panel(.paper)
                    if !note.isEmpty {
                        GlassCard(cornerRadius: 24, padding: 14) { Text(note).font(.astra(size: 14)) }
                    }
                    Button("Delete this food", role: .destructive) {
                        dismiss()
                        guard !isGone else { return }
                        context.delete(entry)
                        context.commit()
                    }
                    .font(.astra(size: 15, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .frosted(in: Capsule(), interactive: true)
                }
                .padding(16)
            }
            .onBackdrop()
            .navigationTitle("Edit food")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(!canSave) }
            }
        }
        .tint(Theme.rose)
        .askToUpdateFood($asksToUpdate, name: food?.name ?? "", to: macros) { update in
            if update { food?.macros = macros }
            store()
        }
    }

    private func save() {
        if food != nil, macros != original { asksToUpdate = true } else { store() }
    }

    private var isGone: Bool { entry.modelContext == nil || entry.isDeleted }

    private func store() {
        guard !isGone else { dismiss(); return }
        entry.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.macros = macros
        entry.count = count
        if meal != entry.meal { entry.meal = meal }
        context.commit()
        dismiss()
    }
}
