import Foundation

/// A day or a week on the dashboard.
struct Period: Equatable {
    enum Length: String, CaseIterable, Identifiable {
        case day = "Day", week = "Week"
        var id: Self { self }
    }

    let days: [Date]
    var range: Range<Date> {
        days[0]..<Calendar.current.dayRange(of: days[days.count - 1]).upperBound
    }

    init(_ length: Length, around date: Date, calendar: Calendar = .current) {
        let start = calendar.startOfDay(for: date)
        switch length {
        case .day: days = [start]
        case .week:
            let first = calendar.dateInterval(of: .weekOfYear, for: start)?.start ?? start
            days = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
        }
    }
}

/// What was eaten on one day.
struct DayTotal: Identifiable, Equatable {
    let day: Date
    var total = Macros()
    var meals = 0
    var id: Date { day }

    /// One for every day of the period, including the empty ones.
    static func list(for period: Period, from entries: [MealEntry]) -> [DayTotal] {
        period.days.map { day in
            let range = Calendar.current.dayRange(of: day)
            let eaten = entries.filter { range.contains($0.date) }
            return DayTotal(day: day, total: eaten.reduce(Macros()) { $0 + $1.total }, meals: eaten.count)
        }
    }

    /// The average over the days that have something logged; an empty day says nothing.
    static func average(_ days: [DayTotal]) -> Macros {
        let logged = days.filter { $0.meals > 0 }
        guard !logged.isEmpty else { return Macros() }
        return logged.reduce(Macros()) { $0 + $1.total } * (1 / Double(logged.count))
    }
}
