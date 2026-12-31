import Charts
import SwiftData
import SwiftUI

/// Protein, carbs, fat and calories against your goals, for a day or a week.
struct DashboardPage: View {
    let today: Date

    @State private var length = Period.Length.day
    @State private var date = Calendar.current.startOfDay(for: .now)
    @State private var editsGoals = false

    private var period: Period { Period(length, around: date) }
    private var isCurrent: Bool { period.range.contains(today) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PageHeader(title: title, subtitle: subtitle)
                Spacer(minLength: 0)
                RoundButton(symbol: "chevron.left", label: "Previous \(length.rawValue.lowercased())") { move(by: -1) }
                RoundButton(symbol: "chevron.right", label: "Next \(length.rawValue.lowercased())") { move(by: 1) }
                    .disabled(isCurrent)
                    .opacity(isCurrent ? 0.4 : 1)
                RoundButton(symbol: "target", label: "Change goals") { editsGoals = true }
            }
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 10)
            Picker("Show", selection: $length) {
                ForEach(Period.Length.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16).padding(.bottom, 6)
            PeriodView(period: period, editsGoals: $editsGoals).id(period.days)
        }
        .background { Backdrop() }
        .onChange(of: today) { old, new in if date == old { date = new } }
        .onChange(of: length) { if period.range.contains(today) { date = today } }
        .sheet(isPresented: $editsGoals) { GoalsEditor() }
    }

    private var title: String {
        switch length {
        case .week: isCurrent ? "This week" : "Week"
        case .day where date == today: "Today"
        case .day where date == Calendar.current.date(byAdding: .day, value: -1, to: today): "Yesterday"
        case .day: date.formatted(.dateTime.day().month(.abbreviated))
        }
    }

    private var subtitle: String {
        guard length == .week, let first = period.days.first, let last = period.days.last else {
            return date.formatted(.dateTime.weekday(.wide).day().month(.wide))
        }
        return (first..<last).formatted(.interval.day().month(.abbreviated))
    }

    private func move(by step: Int) {
        let unit: Calendar.Component = length == .day ? .day : .weekOfYear
        guard let next = Calendar.current.date(byAdding: unit, value: step, to: date) else { return }
        withAnimation(.smooth) { date = min(next, today) }
    }
}

private struct PeriodView: View {
    let period: Period
    @Binding var editsGoals: Bool
    @Query private var entries: [MealEntry]
    @Query private var saved: [DailyGoals]

    init(period: Period, editsGoals: Binding<Bool>) {
        self.period = period
        _editsGoals = editsGoals
        let start = period.range.lowerBound, end = period.range.upperBound
        _entries = Query(filter: #Predicate { $0.date >= start && $0.date < end })
    }

    private var goals: Macros { saved.first?.macros ?? Macros() }

    var body: some View {
        let days = DayTotal.list(for: period, from: entries)
        ScrollView {
            VStack(spacing: Theme.gap) {
                SummaryCard(days: days, goals: goals)
                if goals == Macros() {
                    GlassCard(cornerRadius: 24, padding: 16) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("No goals yet").font(.astra(size: 16, weight: .semibold))
                            Text("Set daily goals here, or tell Astra, like “set my protein goal to 150”.")
                                .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.75))
                            DropletButton(title: "Set goals", symbol: "target", height: 50) { editsGoals = true }
                        }
                    }
                }
                if days.count > 1 {
                    WeekChart(days: days, goals: goals)
                    DayTable(days: days)
                }
            }
            .padding(.horizontal, 16).padding(.top, 5).padding(.bottom, 20)
        }
    }
}

/// One day's numbers, or the week's daily average.
private struct SummaryCard: View {
    let days: [DayTotal]
    let goals: Macros

    private var isWeek: Bool { days.count > 1 }
    private var logged: Int { days.count { $0.meals > 0 } }
    private var shown: Macros { DayTotal.average(days) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    Text(shown.calories.whole)
                        .font(.astra(size: 64, weight: .light)).tracking(-2)
                        .padding(.trailing, 2)
                        .contentTransition(.numericText())
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(isWeek ? "kcal a day,\non average" : goals.calories > 0 ? "kcal of\n\(goals.calories.whole)" : "kcal\neaten")
                        .font(.astra(size: 15)).foregroundStyle(Theme.ink.opacity(0.7))
                }
                .frame(height: 62)
                .accessibilityElement(children: .combine)
                if goals.calories > 0 {
                    GoalMeter.Bar(share: shown.calories / goals.calories, tint: Measure.calories.tint)
                    Text(GoalMeter.distance(shown.calories, to: goals.calories, unit: "kcal", isAverage: isWeek)
                         + (isWeek ? " the \(goals.calories.whole) goal" : ""))
                        .font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7))
                }
            }
            VStack(spacing: 14) {
                ForEach([Measure.protein, .carbs, .fat]) {
                    GoalMeter(measure: $0, value: shown[keyPath: $0.path], goal: goals[keyPath: $0.path],
                              isAverage: isWeek)
                }
            }
            .padding(14)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            if isWeek {
                Text(logged == 0 ? "Nothing logged this week"
                     : "Averaged over the \(logged) \(logged == 1 ? "day" : "days") with something logged")
                    .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.7))
            }
        }
        .foregroundStyle(Theme.ink)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(.paper, radius: 34)
    }
}

/// One number for each day of the week, with the goal as a line.
private struct WeekChart: View {
    let days: [DayTotal]
    let goals: Macros
    @State private var measure = Measure.protein
    @State private var touched: String?

    private var goal: Double { goals[keyPath: measure.path] }
    private var selected: DayTotal? { days.first { label($0) == touched } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                ForEach(Measure.allCases) { choice in
                    Button { withAnimation(.smooth) { measure = choice } } label: {
                        Text(choice.name)
                            .font(.astra(size: 14, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(measure == choice ? Theme.onSolid : Theme.ink)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Capsule().fill(measure == choice ? Theme.solid : Theme.inset))
                    }
                    .buttonStyle(Squish())
                    .accessibilityAddTraits(measure == choice ? .isSelected : [])
                }
            }
            Text(caption).font(.astra(size: 15, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            Chart {
                ForEach(days) { day in
                    BarMark(x: .value("Day", label(day)), y: .value(measure.name, day.total[keyPath: measure.path]), width: 22)
                        .foregroundStyle(measure.tint)
                        .opacity(selected == nil || selected == day ? 1 : 0.4)
                        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
                }
                if goal > 0 {
                    RuleMark(y: .value("Goal", goal))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .foregroundStyle(Theme.ink.opacity(0.7))
                }
            }
            .chartXScale(domain: days.map(label))
            .chartXSelection(value: $touched)
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(Theme.ink.opacity(0.12))
                    AxisValueLabel().font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7))
                }
            }
            .chartXAxis {
                AxisMarks { AxisValueLabel().font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7)) }
            }
            .frame(height: 190)
        }
        .foregroundStyle(Theme.ink)
        .padding(16)
        .panel(.paper, radius: 34)
    }

    private func label(_ day: DayTotal) -> String { day.day.formatted(.dateTime.weekday(.abbreviated)) }

    private var caption: String {
        if let selected {
            let value = "\(selected.total[keyPath: measure.path].whole) \(measure.unit)"
            return "\(selected.day.formatted(.dateTime.weekday(.wide))): \(value)"
        }
        return goal > 0 ? "\(measure.name) by day · dashed line: goal, \(goal.whole) \(measure.unit)"
                        : "\(measure.name) by day, in \(measure.unit)"
    }
}

/// The same week as numbers.
private struct DayTable: View {
    let days: [DayTotal]

    var body: some View {
        GlassCard(cornerRadius: 24, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                SectionLabel(text: "Each day", tint: Theme.ink)
                ForEach(days) { day in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(day.day.formatted(.dateTime.weekday(.abbreviated)))
                            .font(.astra(size: 15, weight: .medium)).frame(width: 40, alignment: .leading)
                        if day.meals > 0 {
                            MacroLine(macros: day.total)
                            Spacer(minLength: 4)
                            Text("\(day.total.calories.whole) kcal").font(.astra(size: 14, weight: .medium)).monospacedDigit()
                        } else {
                            Text("Nothing logged").font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.75))
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// Changes the daily goals. Astra can change them too.
struct GoalsEditor: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var saved: [DailyGoals]
    @State private var goals = Macros()

    private var fromMacros: Double { goals.protein * 4 + goals.carbs * 4 + goals.fat * 9 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.gap) {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel(text: "Every day")
                        ForEach(Measure.allCases) {
                            NumberField(label: $0.name, unit: $0.unit, value: binding(for: $0), tint: $0.tint)
                        }
                        if fromMacros > 0 {
                            Text("Your protein, carbs and fat add up to about \(fromMacros.whole) kcal.")
                                .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.7))
                        }
                    }
                    .padding(14)
                    .panel(.paper)
                    GlassCard(cornerRadius: 24, padding: 14) {
                        Text("Leave one empty for no goal. You can also tell Astra, like “set my protein goal to 150”.")
                            .font(.astra(size: 14))
                    }
                }
                .padding(16)
            }
            .onBackdrop()
            .navigationTitle("Daily goals")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
        }
        .tint(Theme.rose)
        .onAppear { goals = saved.first?.macros ?? Macros() }
    }

    private func binding(for measure: Measure) -> Binding<Double> {
        Binding(get: { goals[keyPath: measure.path] }, set: { goals[keyPath: measure.path] = $0 })
    }

    private func save() {
        if let current = saved.first { current.macros = goals } else { context.insert(DailyGoals(macros: goals)) }
        context.commit()
        dismiss()
    }
}
