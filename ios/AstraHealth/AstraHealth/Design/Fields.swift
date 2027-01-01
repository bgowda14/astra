import SwiftUI

/// A round frosted button with one symbol.
struct RoundButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) { RoundSymbol(symbol: symbol, size: size) }
            .buttonStyle(Squish())
            .accessibilityLabel(label)
    }
}

struct RoundSymbol: View {
    let symbol: String
    var size: CGFloat = 44

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.38, weight: .medium))
            .foregroundStyle(Theme.ink)
            .frame(width: size, height: size)
            .frosted(in: Circle(), interactive: true)
            .contentShape(Circle())
    }
}

/// A number the user can type. The value follows every keystroke.
struct NumberField: View {
    let label: String
    let unit: String
    @Binding var value: Double
    var tint = Theme.ink
    @State private var text = ""

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 8, height: 8)
            Text(label).font(.astra(size: 15, weight: .medium))
            Spacer()
            TextField("0", text: $text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .font(.astra(size: 20, weight: .medium))
                .monospacedDigit()
                .accessibilityLabel(label)
            Text(unit).font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.7))
                .frame(width: 32, alignment: .leading)
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(Theme.inset, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onAppear { text = Self.write(value) }
        .onChange(of: text) { value = Self.read(text) }
        .onChange(of: value) { if Self.read(text) != value { text = Self.write(value) } }
    }

    static func read(_ text: String) -> Double {
        let number = Double(text.replacingOccurrences(of: ",", with: ".")) ?? 0
        return number.isFinite ? max(0, number) : 0
    }

    private static func write(_ value: Double) -> String { value == 0 ? "" : value.tidy }
}

/// Name and the four numbers, as edited everywhere in the app.
struct FoodFields: View {
    @Binding var name: String
    @Binding var macros: Macros
    var namePrompt = "What is it?"

    var body: some View {
        VStack(spacing: 8) {
            TextField(namePrompt, text: $name, axis: .vertical)
                .font(.astra(size: 20, weight: .medium))
                .lineLimit(1...3)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Theme.inset, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityLabel("Name")
            NumberField(label: "Calories", unit: "kcal", value: $macros.calories, tint: Theme.rose)
            NumberField(label: "Protein", unit: "g", value: $macros.protein, tint: Theme.sage)
            NumberField(label: "Carbs", unit: "g", value: $macros.carbs, tint: Theme.ember)
            NumberField(label: "Fat", unit: "g", value: $macros.fat, tint: Theme.plum)
        }
        .foregroundStyle(Theme.ink)
    }
}

/// "24 g protein · 60 g carbs · 12 g fat"
struct MacroLine: View {
    let macros: Macros

    var body: some View {
        Text("\(macros.protein.tidy) g protein · \(macros.carbs.tidy) g carbs · \(macros.fat.tidy) g fat")
            .font(.astra(size: 12))
            .foregroundStyle(Theme.ink.opacity(0.75))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

extension View {
    /// A list row that is just our card on the desert.
    func cardRow() -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: Theme.gap / 2, leading: 16, bottom: Theme.gap / 2, trailing: 16))
    }

    /// A list, scroll view or form on the desert.
    func onBackdrop(keyboardDone: Bool = true) -> some View {
        scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background { Backdrop() }
            .toolbar {
                // The number pad has no key of its own to put it away.
                if keyboardDone {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Done") {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        }
                    }
                }
            }
    }

    /// Asks whether corrected numbers should also become the saved ones.
    func askToUpdateFood(_ isAsking: Binding<Bool>, name: String, to macros: Macros,
                         answer: @escaping (_ update: Bool) -> Void) -> some View {
        alert("Update “\(name)” in My Foods?", isPresented: isAsking) {
            Button("Update saved values") { answer(true) }
            Button("Only this meal") { answer(false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("One serving would be \(macros.calories.tidy) kcal, \(macros.protein.tidy) g protein, "
                 + "\(macros.carbs.tidy) g carbs and \(macros.fat.tidy) g fat.")
        }
    }
}

/// Breakfast, lunch, dinner or snacks.
struct MealPicker: View {
    @Binding var meal: Meal

    var body: some View {
        Picker("Meal", selection: $meal) {
            ForEach(Meal.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
    }
}
