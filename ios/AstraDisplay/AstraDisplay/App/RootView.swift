import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var appState
    @Environment(VoiceEngine.self) private var voice
    @Environment(ConnectionManager.self) private var connection
    /// Page to go back to after a voice conversation pulled us to Astra.
    @State private var returnPage: AstraPage?
    /// Endless slot counter; the visible page is `position` wrapped into the
    /// page list, so swiping past either end loops around.
    @State private var position = 0
    @GestureState private var drag: CGFloat = 0
    /// Where the page's list was when this swipe began (nil = no swipe).
    @State private var swipeStartEdges: AppState.ScrollEdges?
    /// Last time anyone touched the screen or talked to Astra.
    @State private var lastActivity = Date()
    /// Left on another page this long with nobody around, it glides back to the clock.
    private static let idleReturn: TimeInterval = 3 * 60

    private static var pages: [AstraPage] { AstraPage.shown }
    private static var count: Int { pages.count }
    private var page: AstraPage { Self.pages[Self.wrap(position)] }
    private static func wrap(_ i: Int) -> Int { ((i % count) + count) % count }

    var body: some View {
        ZStack {
            AuroraBackground(isNight: appState.isNight)

            GeometryReader { geo in
                let h = geo.size.height
                let half = Self.count / 2
                ZStack {
                    // Each page appears exactly once, laid out around the current slot.
                    ForEach((position - half)...(position + Self.count - 1 - half), id: \.self) { slot in
                        let p = Self.pages[Self.wrap(slot)]
                        let distance = CGFloat(slot - position) - drag / h
                        pageView(p)
                            .frame(width: geo.size.width, height: h)
                            .scaleEffect(1 - min(abs(distance), 1) * 0.06)
                            .opacity(1 - min(abs(distance), 1) * 0.6)
                            .blur(radius: min(abs(distance), 1) * 8)
                            .offset(y: CGFloat(slot - position) * h + drag)
                            .allowsHitTesting(slot == position)
                    }
                }
                .frame(width: geo.size.width, height: h)
                .clipped()
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 18)
                        .updating($drag) { value, state, _ in
                            guard !appState.isPagerLocked else { return }
                            guard abs(value.translation.height) > abs(value.translation.width) else { return }
                            guard mayTurnPage(dy: value.translation.height,
                                              edges: swipeStartEdges ?? appState.edges(for: page)) else { return }
                            state = value.translation.height
                        }
                        .onChanged { _ in
                            if swipeStartEdges == nil { swipeStartEdges = appState.edges(for: page) }
                        }
                        .onEnded { value in
                            let start = swipeStartEdges ?? appState.edges(for: page)
                            swipeStartEdges = nil
                            guard !appState.isPagerLocked else { return }
                            guard abs(value.translation.height) > abs(value.translation.width) else { return }
                            guard mayTurnPage(dy: value.translation.height, edges: start) else { return }
                            let travel = value.predictedEndTranslation.height
                            if travel < -h * 0.22 { move(by: 1) } else if travel > h * 0.22 { move(by: -1) }
                        })
            }
            .ignoresSafeArea()

            HStack {
                Spacer()
                PageIndicator(selection: page) { target in
                    returnPage = nil
                    go(to: target)
                }
            }
            .padding(.trailing, 8)
            // The dots may overflow while the keyboard is up; otherwise their
            // fixed height pushes every page off the top.
            .frame(minHeight: 0, maxHeight: .infinity)

            VStack {
                HStack(spacing: 8) {
                    TimerChips()
                    Spacer()
                    VoicePill()
                    ConnectionPill()
                }
                Spacer()
            }
            .padding(.top, 14)
            .padding(.trailing, 64)
        }
        .overlay {
            // Night dimming: a soft dark veil on top of everything.
            Color.black
                .opacity(appState.isNight ? 0.35 : 0)
                .allowsHitTesting(false)
                .ignoresSafeArea()
        }
        .animation(.easeInOut(duration: 1.2), value: appState.isNight)
        // Any touch anywhere counts as activity (observed at the window, so it
        // can't block buttons or swipes).
        .background(TouchWatcher { lastActivity = Date() })
        // The system volume control the display phone uses for "turn it up".
        .overlay(alignment: .topLeading) {
            if SystemVolume.isDisplayPhone {
                HiddenVolumeControl().frame(width: 1, height: 1).allowsHitTesting(false)
            }
        }
        .onChange(of: connection.volumeRequest?.id) {
            guard SystemVolume.isDisplayPhone, let req = connection.volumeRequest else { return }
            if let level = req.level { SystemVolume.shared.set(level / 100) }
            if let change = req.change { SystemVolume.shared.change(by: change / 100) }
        }
        .onChange(of: voice.phase) { lastActivity = Date() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                returnToClockIfIdle()
            }
        }
        .fullScreenCover(isPresented: Bindable(appState).showTVRemote, onDismiss: { lastActivity = Date() }) {
            TVRemoteView { appState.showTVRemote = false }
        }
        .sensoryFeedback(.selection, trigger: position)
        // The "New Note" shortcut (Siri, Action button) jumps to Notes.
        .onChange(of: PrivateNotes.shared.wantsNewNote, initial: true) {
            guard PrivateNotes.shared.wantsNewNote else { return }
            returnPage = nil
            go(to: .notes)
        }
        .onChange(of: position, initial: true) { appState.visiblePage = page }
        // "Hey Astra" from any page jumps to the orb, then comes back after.
        .onChange(of: voice.conversationStarts) {
            guard page != .astra else { return }
            returnPage = page
            go(to: .astra)
        }
        .onChange(of: voice.conversationEnds) {
            guard let back = returnPage, page == .astra else { returnPage = nil; return }
            returnPage = nil
            Task {
                try? await Task.sleep(for: .seconds(2))
                go(to: back)
            }
        }
    }

    private func returnToClockIfIdle() {
        let talking = [.listening, .thinking, .speaking].contains(voice.phase)
        guard page != .clock, !talking, !appState.showTVRemote, !(page == .notes && appState.isWriting),
              Date().timeIntervalSince(lastActivity) >= Self.idleReturn else { return }
        returnPage = nil
        go(to: .clock)
    }

    /// A page with a scrolling list turns only from the list's end: swipe up
    /// at the bottom for the next page, down at the top for the previous one.
    private func mayTurnPage(dy: CGFloat, edges: AppState.ScrollEdges) -> Bool {
        dy < 0 ? edges.bottom : edges.top
    }

    /// Takes the shortest way around the loop.
    private func go(to target: AstraPage) {
        guard let to = Self.pages.firstIndex(of: target), let from = Self.pages.firstIndex(of: page) else { return }
        var delta = to - from
        if delta > Self.count / 2 { delta -= Self.count }
        if delta < -Self.count / 2 { delta += Self.count }
        move(by: delta)
    }

    private func move(by delta: Int) {
        guard delta != 0 else { return }
        withAnimation(.spring(response: 0.55, dampingFraction: 0.86)) {
            position += delta
        }
    }

    @ViewBuilder
    private func pageView(_ p: AstraPage) -> some View {
        switch p {
        case .clock: ClockPage()
        case .astra: AstraPageView()
        case .calendar: CalendarPage()
        case .lights: LightsPage()
        case .remote: TVControlPage()
        case .priorities: PrioritiesPage()
        case .notes: NotesPage()
        case .alerts: HomePage()
        }
    }
}

/// Vertical glass capsule of page dots on the trailing edge.
struct PageIndicator: View {
    let selection: AstraPage
    let onSelect: (AstraPage) -> Void

    var body: some View {
        VStack(spacing: 10) {
            ForEach(AstraPage.shown) { p in
                let active = selection == p
                Button {
                    onSelect(p)
                } label: {
                    Image(systemName: p.symbol)
                        .font(.system(size: active ? 14 : 13, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? .black : .white.opacity(0.45))
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())   // the whole spot, not just the thin symbol
                        .background {
                            if active {
                                Circle()
                                    .fill(Theme.cyan)
                                    .shadow(color: Theme.cyan.opacity(0.8), radius: 8)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 8)
        .glassEffect(.regular, in: .capsule)
        .animation(.smooth, value: selection)
    }
}

/// Running timers, as small countdown chips along the top. Tap one to stop it.
struct TimerChips: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        if !connection.timers.isEmpty {
            HStack(spacing: 8) {
                ForEach(connection.timers) { timer in
                    Button { connection.cancelTimer(timer) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "timer").font(.system(size: 11, weight: .semibold))
                            if !timer.label.isEmpty {
                                Text(timer.label).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            }
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(Self.clock(timer.ends.timeIntervalSince(context.date)))
                                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            }
                        }
                        .foregroundStyle(Theme.amber)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Timer \(timer.label), tap to stop")
                }
            }
            .padding(.leading, 20)
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(Int(seconds.rounded(.up)), 0)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Shows whether Astra is listening for her name.
struct VoicePill: View {
    @Environment(VoiceEngine.self) private var voice

    var body: some View {
        let armed = voice.phase != .off
        HStack(spacing: 6) {
            Image(systemName: armed ? "mic.fill" : "mic.slash.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(voice.phase == .listening ? Theme.mint : (armed ? .white.opacity(0.7) : .white.opacity(0.35)))
                .symbolEffect(.variableColor.iterative, isActive: voice.phase == .listening)
            if voice.claps.count > 0 {
                // Each clap that counts shows up here: 👏 1, 2.
                Text("👏 \(voice.claps.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.amber)
                    .contentTransition(.numericText())
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(minWidth: 30, minHeight: 30)
        .padding(.horizontal, voice.claps.count > 0 ? 8 : 0)
        .glassEffect(.regular, in: .capsule)
        .animation(.smooth(duration: 0.2), value: voice.claps.count)
        .accessibilityLabel(armed ? "Listening for Hey Astra" : "Microphone off")
    }
}

struct ConnectionPill: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .shadow(color: color, radius: 4)
                .symbolEffect(.pulse, isActive: connection.status == .connecting)
            Text(connection.status.label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .animation(.smooth, value: connection.status)
    }

    private var color: Color {
        switch connection.status {
        case .connected: Theme.mint
        case .connecting: Theme.amber
        case .disconnected: .white.opacity(0.35)
        }
    }
}
