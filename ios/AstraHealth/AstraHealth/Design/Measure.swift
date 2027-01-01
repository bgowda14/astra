import SwiftUI

/// The four numbers the app tracks, each with its own name and colour everywhere.
enum Measure: String, CaseIterable, Identifiable {
    case calories = "Calories", protein = "Protein", carbs = "Carbs", fat = "Fat"

    var id: Self { self }
    var name: String { rawValue }
    var unit: String { self == .calories ? "kcal" : "g" }

    var tint: Color {
        switch self {
        case .calories: Theme.rose
        case .protein: Theme.sage
        case .carbs: Theme.ember
        case .fat: Theme.plum
        }
    }

    var path: WritableKeyPath<Macros, Double> {
        switch self {
        case .calories: \.calories
        case .protein: \.protein
        case .carbs: \.carbs
        case .fat: \.fat
        }
    }
}

extension Double {
    /// "1,240"
    var whole: String { rounded().formatted(.number.precision(.fractionLength(0))) }
}

/// A name, a figure and a bar that fills up towards the goal.
struct GoalMeter: View {
    let measure: Measure
    let value: Double
    let goal: Double
    /// A daily average isn't something to finish today, so it is "under" instead of "left".
    var isAverage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(measure.tint).frame(width: 8, height: 8)
                Text(measure.name).font(.astra(size: 15, weight: .medium))
                Spacer(minLength: 4)
                Text("\(value.whole) \(measure.unit)")
                    .font(.astra(size: 20, weight: .medium))
                    .contentTransition(.numericText())
                if goal > 0 {
                    Text("of \(goal.whole)").font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.7))
                }
            }
            if goal > 0 {
                Bar(share: value / goal, tint: measure.tint)
                Text(Self.distance(value, to: goal, unit: measure.unit, isAverage: isAverage))
                    .font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7))
            }
        }
        .foregroundStyle(Theme.ink)
        .accessibilityElement(children: .combine)
    }

    static func distance(_ value: Double, to goal: Double, unit: String, isAverage: Bool = false) -> String {
        let left = goal.rounded() - value.rounded()
        if left == 0 { return isAverage ? "Right on" : "Goal reached" }
        return left > 0 ? "\(left.whole) \(unit) \(isAverage ? "under" : "left")" : "\((-left).whole) \(unit) over"
    }

    struct Bar: View {
        let share: Double
        let tint: Color

        var body: some View {
            Capsule().fill(tint.opacity(0.2))
                .frame(height: 8)
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        Capsule().fill(tint)
                            .frame(width: share <= 0 ? 0 : max(8, geo.size.width * min(share, 1)))
                    }
                }
                .animation(.smooth, value: share)
                .accessibilityHidden(true)
        }
    }
}

/// A ring that fills up towards the goal. Without a goal it stays empty.
struct GoalRing<Middle: View>: View {
    let value: Double
    let goal: Double
    let tint: Color
    let width: CGFloat
    @ViewBuilder let middle: Middle

    var body: some View {
        let share = goal > 0 ? min(value / goal, 1) : 0
        ZStack {
            Circle().stroke(tint.opacity(0.2), lineWidth: width)
            if share > 0 {
                Circle().trim(from: 0, to: share)
                    .stroke(tint, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            middle
        }
        .padding(width / 2)
        .animation(.smooth, value: share)
    }
}

/// "68%", and more than 100% when over the goal.
struct GoalPercent: View {
    let value: Double
    let goal: Double
    let size: CGFloat

    var body: some View {
        Text(Self.text(value, of: goal))
            .font(.astra(size: size, weight: .medium))
            .contentTransition(.numericText())
            .lineLimit(1).minimumScaleFactor(0.6)
            .accessibilityLabel(goal > 0 ? "\(Self.text(value, of: goal)) of the goal" : "No goal")
    }

    nonisolated static func text(_ value: Double, of goal: Double) -> String {
        goal > 0 ? "\((value / goal * 100).whole)%" : "–"
    }
}
