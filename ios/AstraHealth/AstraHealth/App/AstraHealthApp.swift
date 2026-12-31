import SwiftData
import SwiftUI

@main
struct AstraHealthApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
            .modelContainer(for: [MealEntry.self, LibraryFood.self])
    }
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    /// Start of today; moves on by itself at midnight.
    @State private var today = Calendar.current.startOfDay(for: .now)

    var body: some View {
        TabView {
            HomePage(today: today)
                .tabItem { Label("Diary", systemImage: "fork.knife") }
            FoodsPage(today: today)
                .tabItem { Label("My Foods", systemImage: "star.fill") }
        }
        .tint(Theme.rose)
        .onChange(of: scenePhase) { refreshToday() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            refreshToday()
        }
    }

    private func refreshToday() {
        let start = Calendar.current.startOfDay(for: .now)
        if start != today { today = start }
    }
}
