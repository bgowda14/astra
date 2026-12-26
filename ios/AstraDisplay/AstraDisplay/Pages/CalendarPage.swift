import SwiftUI

/// Apple Calendar, read-only (the server reads iCloud; nothing here can change it).
struct CalendarPage: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let live = connection.events.filter { !$0.isOver }
        HStack(alignment: .top, spacing: Theme.gap) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: -12) {
                    Text(Date().formatted(.dateTime.month(.abbreviated)))
                        .font(.astra(size: 52)).tracking(-2.5)
                    Text(Date().formatted(.dateTime.year()))
                        .font(.astra(size: 34)).tracking(-1.5)
                        .foregroundStyle(Theme.ink.opacity(0.42))
                }
                Spacer(minLength: 0)
                MonthGrid(busyDays: Set(connection.events.map { Calendar.current.startOfDay(for: $0.start) }))
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(width: 300)
            .frame(maxHeight: .infinity)
            .background(alignment: .topTrailing) { FrostedSun(size: 66).frame(height: 88).padding(8) }
            .panel(.paper, radius: 34)

            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "Coming up", tint: Theme.ink.opacity(0.8))
                    .padding(.leading, 6).padding(.top, 4)
                if live.isEmpty {
                    GlassCard(cornerRadius: 22, padding: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Nothing scheduled").font(.astra(size: 16, weight: .semibold))
                            Text("Your Apple Calendar · next 7 days")
                                .font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7))
                        }
                    }
                } else {
                    PagerScrollView(page: .calendar) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(live) { event in EventRow(event: event, first: event.id == live.first?.id) }
                        }
                        .padding(.bottom, 20)
                    }
                }
            }
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.vertical, Theme.pageVertical)
    }
}

private struct EventRow: View {
    let event: ConnectionManager.CalendarEvent
    /// The next one up gets the black card.
    var first = false

    var body: some View {
        let today = Calendar.current.isDateInToday(event.start)
        // On the black card the colours need their night versions, which it brings itself.
        let highlighted = AstraConfig.highlightWord.map { event.title.localizedCaseInsensitiveContains($0) } ?? false
        let tint = highlighted ? Theme.coral
            : today ? Theme.rose : Theme.plum
        GlassCard(style: first ? .coal : .frost, cornerRadius: 24, padding: 14) {
            HStack(spacing: 14) {
                Capsule().fill(tint).frame(width: 4, height: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(event.title).font(.astra(size: 16, weight: .semibold)).lineLimit(2)
                    Text([event.location, event.calendar].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7)).lineLimit(1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(day)
                        .font(.astra(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink.opacity(0.7))
                    Text(event.allDay ? "All day" : event.start.formatted(date: .omitted, time: .shortened))
                        .font(.astra(size: 13, weight: .semibold))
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

        VStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(Array(symbols.enumerated()), id: \.offset) { _, s in
                    Text(s)
                        .font(.astra(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.ink.opacity(0.7))
                        .frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7), spacing: 1) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, day in
                    if let day {
                        let date = cal.date(byAdding: .day, value: day - 1, to: first)!
                        Text("\(day)")
                            .font(.astra(size: 14, weight: day == today ? .bold : .regular))
                            .monospacedDigit()
                            .foregroundStyle(day == today ? .white : Theme.ink.opacity(day < today ? 0.45 : 0.9))
                            .frame(width: 31, height: 31)
                            .background {
                                if day == today {
                                    Circle().fill(Color(red: 0.86, green: 0.29, blue: 0.41))
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if busyDays.contains(date) && day != today {
                                    Circle().fill(Theme.rose).frame(width: 4, height: 4).offset(y: -2)
                                }
                            }
                    } else {
                        Color.clear.frame(height: 31)
                    }
                }
            }
        }
    }

    private func rotated(_ a: [String], by n: Int) -> [String] {
        Array(a[n...] + a[..<n])
    }
}
