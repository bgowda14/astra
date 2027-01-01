import Foundation
import SwiftData

/// Calories and macros (grams) for one serving.
struct Macros: Equatable, Sendable {
    var calories = 0.0
    var protein = 0.0
    var carbs = 0.0
    var fat = 0.0

    static func + (a: Macros, b: Macros) -> Macros {
        Macros(calories: a.calories + b.calories, protein: a.protein + b.protein,
               carbs: a.carbs + b.carbs, fat: a.fat + b.fat)
    }

    static func * (a: Macros, n: Double) -> Macros {
        Macros(calories: a.calories * n, protein: a.protein * n, carbs: a.carbs * n, fat: a.fat * n)
    }

    /// To one decimal, so nothing is saved as 13.333333.
    var rounded: Macros {
        func tidy(_ x: Double) -> Double { (x * 10).rounded() / 10 }
        return Macros(calories: calories.rounded(), protein: tidy(protein), carbs: tidy(carbs), fat: tidy(fat))
    }
}

/// Which meal of the day something belongs to. The diary shows one card for each.
enum Meal: String, CaseIterable, Identifiable {
    case breakfast, lunch, dinner, snacks

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .breakfast: "sunrise.fill"
        case .lunch: "sun.max.fill"
        case .dinner: "moon.stars.fill"
        case .snacks: "cup.and.saucer.fill"
        }
    }

    /// The usual meal at this time, when nobody said which one it was. `meal_at` in Astra's food.py is the same.
    static func at(_ date: Date, in calendar: Calendar = .current) -> Meal {
        switch calendar.component(.hour, from: date) {
        case 5..<11: .breakfast
        case 11..<16: .lunch
        case 16..<18: .snacks
        default: .dinner   // and late at night
        }
    }
}

/// One meal of a day with everything in it.
struct MealGroup: Identifiable {
    let meal: Meal
    let entries: [MealEntry]

    var id: Meal { meal }
    var total: Macros { entries.reduce(Macros()) { $0 + $1.total } }

    /// The meals that have something in them, in the order of the day.
    static func list(from entries: [MealEntry]) -> [MealGroup] {
        let sorted = Dictionary(grouping: entries.sorted { $0.date < $1.date }, by: \.meal)
        return Meal.allCases.compactMap { meal in sorted[meal].map { MealGroup(meal: meal, entries: $0) } }
    }
}

/// Something eaten.
@Model
final class MealEntry {
    var date: Date
    var name: String
    var calories: Double
    var protein: Double
    var carbs: Double
    var fat: Double
    /// How many servings; the numbers above are for one.
    var count: Double
    var note: String
    /// The My Foods item this came from or was starred into.
    var foodID: UUID?
    /// Logged with the +1 button. There is at most one of these per food per day.
    var isCounter: Bool
    /// The `Meal` the user or Astra chose. Missing means it goes by the time.
    var chosenMeal: String?
    /// The same on this phone and with Astra. Missing only on meals from before syncing existed.
    var recordID: UUID?
    var needsSync: Bool = true
    var changedAt: Date = Date.distantPast

    init(date: Date = .now, name: String, macros: Macros, count: Double = 1, note: String = "",
         foodID: UUID? = nil, isCounter: Bool = false, meal: Meal? = nil) {
        self.date = date
        self.name = name
        self.calories = macros.calories
        self.protein = macros.protein
        self.carbs = macros.carbs
        self.fat = macros.fat
        self.count = count
        self.note = note
        self.foodID = foodID
        self.isCounter = isCounter
        self.chosenMeal = meal?.rawValue
        self.recordID = UUID()
    }

    var macros: Macros {
        get { Macros(calories: calories, protein: protein, carbs: carbs, fat: fat) }
        set { calories = newValue.calories; protein = newValue.protein; carbs = newValue.carbs; fat = newValue.fat }
    }

    var total: Macros { macros * count }

    var meal: Meal {
        get { chosenMeal.flatMap(Meal.init) ?? .at(date) }
        set { chosenMeal = newValue.rawValue }
    }
}

/// A food in the My Foods library.
@Model
final class LibraryFood {
    @Attribute(.unique) var id: UUID
    var name: String
    var calories: Double
    var protein: Double
    var carbs: Double
    var fat: Double
    var needsSync: Bool = true
    var changedAt: Date = Date.distantPast

    init(id: UUID = UUID(), name: String, macros: Macros) {
        self.id = id
        self.name = name
        self.calories = macros.calories
        self.protein = macros.protein
        self.carbs = macros.carbs
        self.fat = macros.fat
    }

    var macros: Macros {
        get { Macros(calories: calories, protein: protein, carbs: carbs, fat: fat) }
        set { calories = newValue.calories; protein = newValue.protein; carbs = newValue.carbs; fat = newValue.fat }
    }
}

/// The daily targets. There is one of these at most; zero means no goal for that number.
@Model
final class DailyGoals {
    var calories: Double
    var protein: Double
    var carbs: Double
    var fat: Double
    var needsSync: Bool = true
    var changedAt: Date = Date.distantPast

    init(macros: Macros) {
        self.calories = macros.calories
        self.protein = macros.protein
        self.carbs = macros.carbs
        self.fat = macros.fat
    }

    var macros: Macros {
        get { Macros(calories: calories, protein: protein, carbs: carbs, fat: fat) }
        set { calories = newValue.calories; protein = newValue.protein; carbs = newValue.carbs; fat = newValue.fat }
    }
}

extension ModelContext {
    /// Sets how many of a library food the +1 button has logged today. Zero removes it.
    @MainActor func setTodayCount(_ count: Double, of food: LibraryFood, existing: MealEntry?) {
        if let existing {
            if count <= 0 { delete(existing) } else { existing.count = count }
        } else if count > 0 {
            insert(MealEntry(name: food.name, macros: food.macros, count: count, foodID: food.id, isCounter: true))
        }
        commit()
    }
}

extension Calendar {
    /// Midnight to midnight around a date.
    func dayRange(of date: Date) -> Range<Date> {
        let start = startOfDay(for: date)
        return start..<(self.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400))
    }
}
