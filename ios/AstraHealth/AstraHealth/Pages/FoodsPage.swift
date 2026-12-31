import SwiftData
import SwiftUI

/// The My Foods library: tap +1 to log one today.
struct FoodsPage: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \LibraryFood.name) private var foods: [LibraryFood]
    @Query private var counters: [MealEntry]

    @State private var isAdding = false
    @State private var editing: LibraryFood?
    @State private var counting: LibraryFood?
    @State private var countText = ""

    init(today: Date) {
        let range = Calendar.current.dayRange(of: today)
        let start = range.lowerBound, end = range.upperBound
        _counters = Query(filter: #Predicate { $0.isCounter && $0.date >= start && $0.date < end })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PageHeader(title: "My Foods", subtitle: "Tap +1 to log it today")
                Spacer(minLength: 0)
                RoundButton(symbol: "plus", label: "Add a food") { isAdding = true }
            }
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 6)
            List {
                if foods.isEmpty { empty.cardRow() }
                ForEach(foods) { food in
                    row(food)
                        .cardRow()
                        .swipeActions(edge: .trailing) {
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                context.delete(food)
                                try? context.save()
                            }
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .background { Backdrop() }
        .sheet(isPresented: $isAdding) { FoodEditor(food: nil) }
        .sheet(item: $editing) { FoodEditor(food: $0) }
        .alert("How many today?", isPresented: Binding(get: { counting != nil }, set: { if !$0 { counting = nil } }),
               presenting: counting) { food in
            TextField("0", text: $countText).keyboardType(.decimalPad)
            Button("Set") {
                context.setTodayCount(NumberField.read(countText), of: food, existing: counter(for: food))
            }
            Button("Cancel", role: .cancel) {}
        } message: { food in
            Text("Servings of \(food.name) logged with +1. Zero takes it off today.")
        }
    }

    private func counter(for food: LibraryFood) -> MealEntry? { counters.first { $0.foodID == food.id } }

    private var empty: some View {
        GlassCard(cornerRadius: 24, padding: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("No foods yet").font(.astra(size: 16, weight: .semibold))
                Text("Star a meal in your diary, or add one with the plus button")
                    .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.75))
            }
        }
    }

    private func row(_ food: LibraryFood) -> some View {
        let count = counter(for: food)?.count ?? 0
        return GlassCard(cornerRadius: 24, padding: 14) {
            HStack(spacing: 8) {
                Button { editing = food } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(food.name).font(.astra(size: 16, weight: .semibold)).lineLimit(2)
                        Text("\(food.calories.tidy) kcal").font(.astra(size: 14, weight: .medium))
                        MacroLine(macros: food.macros)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Edit")
                Button {
                    countText = count.tidy
                    counting = food
                } label: {
                    Text(count.tidy)
                        .font(.astra(size: 20, weight: .medium))
                        .contentTransition(.numericText())
                        .foregroundStyle(Theme.ink)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Theme.paper, in: Capsule())
                }
                .buttonStyle(Squish())
                .accessibilityLabel("\(count.tidy) today. Change")
                Button {
                    withAnimation(.smooth) {
                        context.setTodayCount(count + 1, of: food, existing: counter(for: food))
                    }
                } label: {
                    Text("+1")
                        .font(.astra(size: 18, weight: .medium))
                        .foregroundStyle(Theme.onSolid)
                        .frame(width: 56, height: 44)
                        .background(Capsule().fill(Theme.solid))
                }
                .buttonStyle(Squish())
                .sensoryFeedback(.success, trigger: count)
                .accessibilityLabel("Log one \(food.name)")
            }
        }
    }
}

/// Adds a food by hand, or changes a saved one.
struct FoodEditor: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    let food: LibraryFood?

    @State private var name: String
    @State private var macros: Macros
    @State private var nameTaken = false

    init(food: LibraryFood?) {
        self.food = food
        _name = State(initialValue: food?.name ?? "")
        _macros = State(initialValue: food?.macros ?? Macros())
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    SectionLabel(text: "One serving")
                    FoodFields(name: $name, macros: $macros, namePrompt: "Name, like “paratha”")
                }
                .padding(14)
                .panel(.paper)
                .padding(16)
            }
            .onBackdrop()
            .navigationTitle(food == nil ? "Add a food" : "Edit food")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(cleanName.isEmpty) }
            }
        }
        .tint(Theme.rose)
        .alert("You already have “\(cleanName)”", isPresented: $nameTaken) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Choose another name.")
        }
    }

    private func save() {
        guard !context.hasFood(named: cleanName, besides: food) else { nameTaken = true; return }
        if let food {
            food.name = cleanName
            food.macros = macros
        } else {
            context.insert(LibraryFood(name: cleanName, macros: macros))
        }
        try? context.save()
        dismiss()
    }
}
