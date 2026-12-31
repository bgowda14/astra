import SwiftData
import SwiftUI

/// Puts a logged meal into My Foods under a name, or takes it out again.
struct StarButton: View {
    @Environment(\.modelContext) private var context
    let entry: MealEntry
    let food: LibraryFood?

    @State private var isNaming = false
    @State private var isRemoving = false
    @State private var nameTaken = false
    @State private var name = ""

    var body: some View {
        Button {
            if food == nil {
                name = entry.name
                isNaming = true
            } else {
                isRemoving = true
            }
        } label: {
            Image(systemName: food == nil ? "star" : "star.fill")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(food == nil ? Theme.ink.opacity(0.6) : Theme.rose)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(food == nil ? "Add to My Foods" : "Remove from My Foods")
        .alert("Add to My Foods", isPresented: $isNaming) {
            TextField("Name", text: $name)
            Button("Add") { add() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Give it a short name, like “protein shake”.")
        }
        .alert("You already have “\(name)”", isPresented: $nameTaken) {
            Button("Choose another name") { isNaming = true }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Remove “\(food?.name ?? "")” from My Foods?", isPresented: $isRemoving) {
            Button("Remove", role: .destructive) {
                if let food { context.delete(food) }
                try? context.save()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Meals you already logged stay in your diary.")
        }
    }

    private func add() {
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard !context.hasFood(named: name) else { nameTaken = true; return }
        let new = LibraryFood(name: name, macros: entry.macros)
        context.insert(new)
        entry.foodID = new.id
        try? context.save()
    }
}

extension ModelContext {
    /// Names are how Claude points at a food, so each may exist only once.
    func hasFood(named name: String, besides food: LibraryFood? = nil) -> Bool {
        let all = (try? fetch(FetchDescriptor<LibraryFood>())) ?? []
        return all.contains { $0.id != food?.id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }
}
