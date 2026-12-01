import SwiftUI

/// Apple Calendar, read-only (the server reads iCloud; nothing here can change it).
struct CalendarPage: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let live = connection.events.filter { !$0.isOver }
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: Date().formatted(.dateTime.month(.wide).year()), subtitle: "Calendar")
                GlassCard(cornerRadius: 30, padding: 18) {
                    MonthGrid(busyDays: Set(connection.events.map { Calendar.current.startOfDay(for: $0.start) }))
                }
                .frame(width: 330)
            }

            VStack(alignment: .leading, spacing: 12) {
                SectionLabel(text: "Coming up", symbol: "sun.horizon.fill")
                    .padding(.top, 50)
                if live.isEmpty {
                    GlassCard(cornerRadius: 22, padding: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Nothing scheduled").font(.system(size: 16, weight: .semibold))
                            Text("Your Apple Calendar · next 7 days")
                                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                        }
                    }
                } else {
                    PagerScrollView(page: .calendar) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(live) { event in EventRow(event: event) }
                        }
                        .padding(.bottom, 20)
                    }
                }
            }
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, 24)
    }
}

private struct EventRow: View {
    let event: ConnectionManager.CalendarEvent

    var body: some View {
        let today = Calendar.current.isDateInToday(event.start)
        let highlighted = AstraConfig.highlightWord.map { event.title.localizedCaseInsensitiveContains($0) } ?? false
        let tint = highlighted ? Theme.magenta
            : today ? Theme.cyan : Theme.violet
        GlassCard(cornerRadius: 22, padding: 14) {
            HStack(spacing: 14) {
                Capsule().fill(tint.gradient).frame(width: 4, height: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(event.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                    Text([event.location, event.calendar].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(day)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(event.allDay ? "All day" : event.start.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tint)
                }
            }
        }
    }

    private var day: String {
        let cal = Calendar.current
        if cal.isDateInToday(event.start) { return "Today" }
        if cal.isDateInTomorrow(event.start) { return "Tomorrow" }
        return event.start.formatted(.dateTime.weekday(.abbreviated).day())
    }
}

private struct MonthGrid: View {
    let busyDays: Set<Date>

    var body: some View {
        let cal = Calendar.current
        let now = Date()
        let first = cal.date(from: cal.dateComponents([.year, .month], from: now))!
        let days = cal.range(of: .day, in: .month, for: now)!.count
        let offset = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        let today = cal.component(.day, from: now)
        let symbols = rotated(cal.veryShortStandaloneWeekdaySymbols, by: cal.firstWeekday - 1)
        let cells: [Int?] = Array(repeating: nil, count: offset) + (1...days).map { $0 }

        VStack(spacing: 8) {
            HStack {
                ForEach(Array(symbols.enumerated()), id: \.offset) { _, s in
                    Text(s)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                        .frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7), spacing: 6) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, day in
                    if let day {
                        let date = cal.date(byAdding: .day, value: day - 1, to: first)!
                        Text("\(day)")
                            .font(.system(size: 14, weight: day == today ? .bold : .regular))
                            .monospacedDigit()
                            .foregroundStyle(day == today ? .black : .white.opacity(day < today ? 0.35 : 0.85))
                            .frame(width: 30, height: 30)
                            .background {
                                if day == today {
                                    Circle().fill(Theme.cyan).shadow(color: Theme.cyan.opacity(0.7), radius: 8)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if busyDays.contains(date) && day != today {
                                    Circle().fill(Theme.violet).frame(width: 4, height: 4).offset(y: 2)
                                }
                            }
                    } else {
                        Color.clear.frame(height: 30)
                    }
                }
            }
        }
    }

    private func rotated(_ a: [String], by n: Int) -> [String] {
        Array(a[n...] + a[..<n])
    }
}
