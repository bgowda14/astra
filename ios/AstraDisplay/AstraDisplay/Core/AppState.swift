import SwiftUI

enum AstraPage: Int, CaseIterable, Identifiable, Hashable {
    case clock, astra, lights, remote, calendar, priorities, notes, alerts

    var id: Int { rawValue }

    /// The pages this phone shows, in order.
    @MainActor static let shown = allCases.filter { $0 != .notes || PrivateNotes.available }

    var title: String {
        switch self {
        case .clock: "Clock"
        case .astra: "Astra"
        case .calendar: "Calendar"
        case .priorities: "Priorities"
        case .notes: "Notes"
        case .lights: "Lights"
        case .remote: "Remote"
        case .alerts: "Home"
        }
    }

    var symbol: String {
        switch self {
        case .clock: "clock"
        case .astra: "sparkle"
        case .calendar: "calendar"
        case .priorities: "envelope.badge"
        case .notes: "note.text"
        case .lights: "lightbulb.fill"
        case .remote: "av.remote.fill"
        case .alerts: "house"
        }
    }
}

@MainActor
@Observable
final class AppState {
    /// Updated every few seconds so night mode follows the real clock.
    private(set) var now = Date()
    /// nil = automatic (22:00–07:00), otherwise forced on/off by the user.
    var nightOverride: Bool?

    var isNight: Bool {
        if let nightOverride { return nightOverride }
        let hour = Calendar.current.component(.hour, from: now)
        return hour >= 22 || hour < 7
    }

    init() {
        // Debug/preview: launch with `-AstraNight NO` (or YES) to force a mode.
        if UserDefaults.standard.object(forKey: "AstraNight") != nil {
            let forced = UserDefaults.standard.bool(forKey: "AstraNight")
            nightOverride = forced
        }
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                self?.now = Date()
            }
        }
    }

    /// Someone is writing a note: don't drift back to the clock.
    var isWriting = false

    /// Counts taps on the ball, which ripple across it.
    var ballPokes = 0

    /// The TV remote is open over the pages.
    var showTVRemote = false

    /// The page on screen (pages off screen skip work like camera stills).
    var visiblePage: AstraPage = .clock

    /// Whether a page's scrolling list is at its top / bottom. The pager only
    /// turns the page from the end of a list, so swipes scroll the list first.
    struct ScrollEdges: Equatable {
        var top = true
        var bottom = true
    }
    var scrollEdges: [AstraPage: ScrollEdges] = [:]
    func edges(for page: AstraPage) -> ScrollEdges { scrollEdges[page] ?? ScrollEdges() }

    /// Controls like the color wheel set this so their drags don't flip pages.
    var pagerLockedUntil = Date.distantPast

    func lockPager() { pagerLockedUntil = Date().addingTimeInterval(0.4) }
    var isPagerLocked: Bool { Date() < pagerLockedUntil }

    func toggleNight() {
        withAnimation(.easeInOut(duration: 1.2)) {
            nightOverride = !isNight
        }
    }
}
