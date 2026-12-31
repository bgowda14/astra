import SwiftData
import SwiftUI

@main
struct AstraHealthApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
            .modelContainer(for: [MealEntry.self, LibraryFood.self, DailyGoals.self, Removal.self])
    }
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    /// Start of today; moves on by itself at midnight.
    @State private var today = Calendar.current.startOfDay(for: .now)

    var body: some View {
        TabView {
            HomePage(today: today)
                .tabItem { Label("Diary", systemImage: "fork.knife") }
            DashboardPage(today: today)
                .tabItem { Label("Dashboard", systemImage: "chart.bar.fill") }
            FoodsPage(today: today)
                .tabItem { Label("My Foods", systemImage: "star.fill") }
        }
        .tint(Theme.rose)
        .onChange(of: scenePhase) { refreshToday() }
        .task(id: scenePhase) {
            // While the app is open, look for things Astra logged.
            guard scenePhase == .active else { return }
            Syncer.shared.use(context)
            while !Task.isCancelled {
                await Syncer.shared.sync()
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            refreshToday()
        }
    }

    private func refreshToday() {
        let start = Calendar.current.startOfDay(for: .now)
        if start != today { today = start }
    }
}
