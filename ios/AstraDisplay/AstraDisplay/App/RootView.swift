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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: The ball

    private static let ballFrame: CGFloat = 441

    /// Where the ball rests on a page, in fractions of the screen.
    private struct Spot: Equatable {
        var x, y, radius: CGFloat
    }
    private func spot(for page: AstraPage) -> Spot {
        switch page {
        case .clock: appState.isNight ? Spot(x: 0.76, y: 0.52, radius: 74) : Spot(x: 0.33, y: 0.34, radius: 104)
        case .astra: Spot(x: 0.265, y: 0.40, radius: 104)
        case .lights: Spot(x: 0.62, y: 0.60, radius: 96)
        case .remote: Spot(x: 0.30, y: 0.42, radius: 84)
        case .calendar: Spot(x: 0.72, y: 0.78, radius: 100)
        case .priorities: Spot(x: 0.76, y: 0.80, radius: 96)
        case .notes: Spot(x: 0.24, y: 0.98, radius: 100)
        case .alerts: Spot(x: 0.78, y: 0.20, radius: 88)
        }
    }

    private var mood: BallMood {
        #if DEBUG
        if let forced = UserDefaults.standard.string(forKey: "AstraBall").flatMap(BallMood.init) { return forced }
        #endif
        return switch voice.phase {
        case .off, .armed: .idle
        case .listening: .listening
        case .thinking: .thinking
        case .speaking: .speaking
        }
    }

    /// Your voice while Astra listens, its own while it talks.
    private func loudness() -> Double {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "AstraBall") != nil {     // a made-up voice, to look at it
            let t = Date().timeIntervalSinceReferenceDate
            return mood == .thinking || mood == .idle ? 0 : max(0, sin(t * 9) * sin(t * 2.3)) * (0.6 + 0.4 * sin(t * 1.1))
        }
        #endif
        return switch voice.phase {
        case .listening: voice.level
        case .speaking: voice.speechLevel
        default: 0
        }
    }

    // MARK: Pages

    private static var pages: [AstraPage] { AstraPage.shown }
    private static var count: Int { pages.count }
    private var page: AstraPage { Self.pages[Self.wrap(position)] }
    private static func wrap(_ i: Int) -> Int { ((i % count) + count) % count }

    var body: some View {
        ZStack {
            Backdrop(isNight: appState.isNight, travel: Double(position))
            // One ball for the whole app: it lives behind the cards and rolls to
            // a new spot on every page.
            GeometryReader { geo in
                let spot = spot(for: page)
                BallView(mood: mood, isNight: appState.isNight, dim: appState.isNight && page == .clock,
                         pokes: appState.ballPokes, lively: page == .astra || mood != .idle,
                         calm: reduceMotion, loudness: loudness)
                    .frame(width: Self.ballFrame, height: Self.ballFrame)
                    .scaleEffect(spot.radius * 2 * CGFloat(BallShader.reach) / Self.ballFrame)
                    .position(x: geo.size.width * spot.x, y: geo.size.height * spot.y)
                    .animation(.spring(response: 0.9, dampingFraction: 0.68), value: spot)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)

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
                VStack(alignment: .trailing, spacing: 8) {
                    StatusPill()
                    PageIndicator(selection: page) { target in
                        returnPage = nil
                        go(to: target)
                    }
                }
            }
            .padding(.trailing, 8)
            // The icons may overflow while the keyboard is up; otherwise their
            // fixed height pushes every page off the top.
            .frame(minHeight: 0, maxHeight: .infinity)

            // Under the Dynamic Island, where no page has anything.
            TimerChips()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.leading, 6)
                .padding(.bottom, 24)
                .ignoresSafeArea()
        }
        .overlay {
            // Night dimming: a soft dark veil on top of everything.
            Color.black
                .opacity(appState.isNight ? 0.25 : 0)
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
        // "Hey Astra" from any page jumps to the ball, then comes back after.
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

/// Glass capsule of page icons on the trailing edge.
struct PageIndicator: View {
    let selection: AstraPage
    let onSelect: (AstraPage) -> Void
    @Namespace private var space

    var body: some View {
        VStack(spacing: 4) {
            ForEach(AstraPage.shown) { p in
                let active = selection == p
                Button {
                    onSelect(p)
                } label: {
                    Image(systemName: p.symbol)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(active ? Theme.onSolid : Theme.ink.opacity(0.65))
                        .frame(width: 32, height: 32)
                        .background {
                            if active {
                                Circle().fill(Theme.solid).matchedGeometryEffect(id: "page", in: space)
                            }
                        }
                        .contentShape(Rectangle())   // the whole spot, not just the thin symbol
                }
                .buttonStyle(.plain)
                .accessibilityLabel(p.title)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(6)
        .frosted(in: .capsule)
        .animation(.spring(response: 0.45, dampingFraction: 0.72), value: selection)
    }
}

/// Running timers, stacked in the corner under the Island. Tap one to stop it.
struct TimerChips: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        if !connection.timers.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(connection.timers) { timer in
                    Button { connection.cancelTimer(timer) } label: {
                        VStack(spacing: -1) {
                            if !timer.label.isEmpty {
                                Text(timer.label).font(.astra(size: 10)).lineLimit(1).opacity(0.7)
                            }
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(Self.clock(timer.ends.timeIntervalSince(context.date)))
                                    .font(.astra(size: 14, weight: .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .frame(width: 62, height: 36)
                        .background(Theme.coal, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(Squish())
                    .accessibilityLabel("Timer \(timer.label), tap to stop")
                }
            }
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(Int(seconds.rounded(.up)), 0)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The microphone, with a dot for the link to home. It opens up to say so when
/// the link is down, and counts your claps.
struct StatusPill: View {
    @Environment(VoiceEngine.self) private var voice
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        let armed = voice.phase != .off
        HStack(spacing: 7) {
            if connection.status != .connected {
                Text(connection.status.label)
                    .font(.astra(size: 12, weight: .medium))
                    .lineLimit(1)
                    .padding(.leading, 12)
                    .transition(.opacity)
            }
            if voice.claps.count > 0 {
                // Each clap that counts shows up here: 👏 1, 2.
                Text("👏 \(voice.claps.count)")
                    .font(.astra(size: 13, weight: .medium))
                    .contentTransition(.numericText())
                    .padding(.leading, 10)
                    .transition(.scale.combined(with: .opacity))
            }
            Image(systemName: armed ? "mic.fill" : "mic.slash.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(voice.phase == .listening ? Theme.rose : Theme.ink.opacity(armed ? 0.85 : 0.5))
                .symbolEffect(.variableColor.iterative, isActive: voice.phase == .listening)
                .frame(width: 44, height: 34)
                .overlay(alignment: .topTrailing) {
                    Circle().fill(color).frame(width: 8, height: 8).padding(7)
                }
        }
        .foregroundStyle(Theme.ink)
        .frosted(in: .capsule)
        .fixedSize()
        .animation(.smooth(duration: 0.25), value: voice.claps.count)
        .animation(.smooth, value: connection.status)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(armed ? "Listening for Hey Astra" : "Microphone off"), \(connection.status.label)")
    }

    private var color: Color {
        switch connection.status {
        case .connected: Theme.sage
        case .connecting: Theme.ember
        case .disconnected: Theme.alarm
        }
    }
}
