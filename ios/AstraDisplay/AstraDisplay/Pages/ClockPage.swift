import SwiftUI

struct ClockPage: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let now = timeline.date
            Group {
                if appState.isNight { NightClock(now: now) } else { day(now) }
            }
            .padding(.leading, Theme.pageLeading)
            .padding(.trailing, Theme.pageTrailing)
            .padding(.vertical, Theme.pageVertical)
        }
        .animation(.smooth(duration: 0.8), value: appState.isNight)
    }

    private func day(_ now: Date) -> some View {
        HStack(spacing: Theme.gap) {
            // The card leaves the sky open above it, where the ball rises.
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(greeting(now)).font(.astra(size: 20)).tracking(-0.5)
                    Spacer()
                    SecondsDial(date: now)
                }
                Spacer(minLength: 0)
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    Text(ClockText.tight(now, by: 9))
                        .font(.astra(size: 142, weight: .light))
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    Text(ClockText.half(now)).font(.astra(size: 20)).opacity(0.6)
                }
                .animation(.smooth(duration: 0.4), value: ClockText.time(now))
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 22).padding(.top, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 232)
            .panel(.frost, radius: 34)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { appState.toggleNight() }
            .onLongPressGesture(minimumDuration: 0.6) { appState.toggleNight() }

            VStack(spacing: Theme.gap) {
                DateCard(date: now)
                WeatherWidget()
                UpNextWidget()
            }
            .frame(width: 252)
        }
        .transition(.opacity)
    }

    private func greeting(_ date: Date) -> String {
        let hello = switch Calendar.current.component(.hour, from: date) {
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        default: "Good evening"
        }
        return AstraConfig.ownerName.map { "\(hello), \($0)" } ?? hello
    }
}

private enum ClockText {
    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "h:mm"
        return f.string(from: date)
    }
    /// The time with its digits close together. The last one keeps its full
    /// width, or its edge would be cut off.
    static func tight(_ date: Date, by amount: CGFloat) -> AttributedString {
        var text = AttributedString(time(date))
        text[text.startIndex..<text.index(beforeCharacter: text.endIndex)].kern = -amount
        return text
    }
    static func half(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated))).filter(\.isLetter)
    }
}

/// Only the time, dim and red, with the ball asleep beside it.
private struct NightClock: View {
    @Environment(AppState.self) private var appState
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                .font(.astra(size: 18))
                .opacity(0.7)
            Text(ClockText.tight(now, by: 10))
                .font(.astra(size: 172, weight: .light))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .foregroundStyle(Theme.nightRed.opacity(0.85))
        .animation(.smooth(duration: 0.4), value: ClockText.time(now))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { appState.toggleNight() }
        .onLongPressGesture(minimumDuration: 0.6) { appState.toggleNight() }
        .transition(.opacity)
    }
}

/// The seconds, as a ring that fills once a minute.
private struct SecondsDial: View {
    let date: Date

    var body: some View {
        let seconds = Calendar.current.component(.second, from: date)
        ZStack {
            Circle().fill(Theme.paper)
            Circle().stroke(Theme.ink.opacity(0.08), lineWidth: 3).padding(5)
            Circle().trim(from: 0, to: Double(seconds + 1) / 60)
                .stroke(Theme.rose, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(5)
                .animation(seconds == 0 ? .none : .linear(duration: 1), value: seconds)
            Text(date.formatted(.dateTime.second(.twoDigits)))
                .font(.astra(size: 15, weight: .medium))
                .contentTransition(.numericText())
        }
        .frame(width: 44, height: 44)
    }
}

/// White card: the date, with a coral sun half behind frosted glass.
struct DateCard: View {
    let date: Date

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: -8) {
                Text(date.formatted(.dateTime.weekday(.abbreviated)))
                    .font(.astra(size: 40)).tracking(-1.5)
                Text(date.formatted(.dateTime.month(.abbreviated).day()))
                    .font(.astra(size: 28)).tracking(-1)
                    .foregroundStyle(Theme.ink.opacity(0.42))
            }
            .foregroundStyle(Theme.ink)
            Spacer(minLength: 0)
        }
        .padding(.leading, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .trailing) { FrostedSun().padding(8) }
        .panel(.paper)
    }
}

/// A coral disc, sharp on one side and blurred where a grey pane covers it.
struct FrostedSun: View {
    var size: CGFloat = 62

    var body: some View {
        let disc = Circle().fill(Theme.blush).frame(width: size, height: size)
        ZStack {
            disc
            ZStack {
                Theme.inset
                disc.blur(radius: 11).offset(x: -size * 0.55).opacity(0.85)
            }
            .frame(width: size * 1.1)
            .frame(maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .offset(x: size * 0.55)
        }
        .frame(width: size * 2.1, alignment: .center)
        .frame(maxHeight: .infinity)
        .accessibilityHidden(true)
    }
}

private struct WeatherWidget: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let w = connection.weather
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                Text(w.map { "\($0.temp)°" } ?? "--°")
                    .font(.astra(size: 40)).tracking(-1.5)
                    .contentTransition(.numericText())
                Spacer()
                Badge(symbol: w?.symbol ?? "cloud.fill", tint: Theme.rose, size: 36)
            }
            Spacer(minLength: 0)
            Text(w?.place ?? "Weather").font(.astra(size: 13, weight: .medium)).lineLimit(1)
            Text(w.map { w in
                ["Feels \(w.feels)°", w.condition, w.rain >= 20 ? "\(w.rain)% rain" : nil]
                    .compactMap { $0 }.joined(separator: " · ")
            } ?? "Waiting for the forecast…")
                .font(.astra(size: 12))
                .foregroundStyle(Theme.ink.opacity(0.72))
                .lineLimit(1)
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 18).padding(.vertical, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .panel()
        .animation(.smooth, value: w)
    }
}

/// Black card: the next thing on the calendar.
private struct UpNextWidget: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            SectionLabel(text: "Up next")
            Spacer(minLength: 0)
            Text(connection.upNext?.title ?? "Nothing scheduled")
                .font(.astra(size: 18, weight: .medium))
                .foregroundStyle(Theme.ink)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            Text(connection.upNext.map(EventTime.describe) ?? "Your Apple Calendar")
                .font(.astra(size: 12))
                .foregroundStyle(Theme.ink.opacity(0.7))
                .lineLimit(1)
        }
        .padding(.horizontal, 18).padding(.vertical, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .panel(.coal)
    }
}

/// "Today 2:00 PM · Zoom", "Tomorrow · All day", "Thu 9:30 AM".
enum EventTime {
    static func describe(_ e: ConnectionManager.CalendarEvent) -> String {
        let cal = Calendar.current
        let day: String
        if cal.isDateInToday(e.start) { day = "Today" }
        else if cal.isDateInTomorrow(e.start) { day = "Tomorrow" }
        else { day = e.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) }
        let time = e.allDay ? "All day" : e.start.formatted(date: .omitted, time: .shortened)
        return [day + (e.allDay ? " · " : " ") + time, e.location].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
