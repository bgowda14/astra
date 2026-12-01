import SwiftUI

struct ClockPage: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let now = timeline.date
            HStack(alignment: .center, spacing: 36) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(now.formatted(.dateTime.weekday(.wide).month(.wide).day()).uppercased())
                        .font(.system(size: 15, weight: .semibold))
                        .tracking(3)
                        .foregroundStyle(appState.isNight ? Theme.nightRed.opacity(0.7) : Theme.cyan.opacity(0.9))

                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(timeString(now))
                            .font(.system(size: 168, weight: .thin))
                            .monospacedDigit()
                            .foregroundStyle(appState.isNight
                                             ? AnyShapeStyle(Theme.nightRed.opacity(0.85))
                                             : AnyShapeStyle(Theme.primaryGradient))
                            .contentTransition(.numericText())
                            .shadow(color: (appState.isNight ? Theme.nightRed : Theme.cyan).opacity(0.35), radius: 30)
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)

                        VStack(alignment: .leading, spacing: 0) {
                            Text(now.formatted(.dateTime.second(.twoDigits)))
                                .font(.system(size: 34, weight: .light))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                            Text(now.formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated))).filter { $0.isLetter })
                                .font(.system(size: 18, weight: .medium))
                                .tracking(2)
                        }
                        .foregroundStyle(appState.isNight ? Theme.nightRed.opacity(0.55) : .white.opacity(0.45))
                    }
                    .animation(.smooth(duration: 0.4), value: now)

                    SecondsBar(date: now, isNight: appState.isNight)
                        .frame(height: 3)
                        .frame(maxWidth: 360)
                        .padding(.top, 4)
                }
                .onTapGesture(count: 2) { appState.toggleNight() }
                .onLongPressGesture(minimumDuration: 0.6) { appState.toggleNight() }

                Spacer(minLength: 0)

                if !appState.isNight {
                    VStack(spacing: 14) {
                        WeatherWidget()
                        UpNextWidget()
                    }
                    .frame(width: 250)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding(.leading, Theme.pageLeading)
            .padding(.trailing, Theme.pageTrailing)
        }
        .animation(.smooth(duration: 0.8), value: appState.isNight)
    }

    private func timeString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "h:mm"
        return f.string(from: date)
    }
}

/// Thin glowing progress line that sweeps once per minute.
private struct SecondsBar: View {
    let date: Date
    let isNight: Bool

    var body: some View {
        let seconds = Double(Calendar.current.component(.second, from: date))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08))
                Capsule()
                    .fill(isNight ? AnyShapeStyle(Theme.nightRed.opacity(0.6)) : AnyShapeStyle(Theme.accentGradient))
                    .frame(width: max(3, geo.size.width * (seconds + 1) / 60))
                    .shadow(color: isNight ? .clear : Theme.cyan.opacity(0.8), radius: 6)
                    .animation(seconds == 0 ? .none : .linear(duration: 1), value: seconds)
            }
        }
    }
}

private struct WeatherWidget: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let w = connection.weather
        GlassCard(cornerRadius: 26, padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: w.map { "Weather · \($0.place)" } ?? "Weather", symbol: "location.fill")
                HStack(alignment: .firstTextBaseline) {
                    Text(w.map { "\($0.temp)°" } ?? "--°")
                        .font(.system(size: 40, weight: .light))
                        .contentTransition(.numericText())
                    Spacer()
                    Image(systemName: w?.symbol ?? "cloud.fill")
                        .symbolRenderingMode(.multicolor)
                        .font(.system(size: 26))
                }
                Text(w.map { w in
                    ["Feels like \(w.feels)°", w.condition, w.rain >= 20 ? "\(w.rain)% rain" : nil]
                        .compactMap { $0 }.joined(separator: " · ")
                } ?? "Waiting for the forecast…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
        }
        .animation(.smooth, value: w)
    }
}

private struct UpNextWidget: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        GlassCard(cornerRadius: 26, padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: "Up next", symbol: "calendar")
                HStack(spacing: 10) {
                    Capsule().fill(Theme.violet).frame(width: 4, height: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        if let next = connection.upNext {
                            Text(next.title)
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(2)
                            Text(EventTime.describe(next))
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.5))
                                .lineLimit(1)
                        } else {
                            Text("Nothing scheduled")
                                .font(.system(size: 15, weight: .semibold))
                            Text("Your Apple Calendar")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                    }
                }
            }
        }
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
