import PhotosUI
import SwiftData
import SwiftUI

/// One day's meals against the goals, and the buttons to add more.
struct HomePage: View {
    let today: Date

    @State private var day = Calendar.current.startOfDay(for: .now)
    @State private var isPickingDay = false
    @State private var showsSettings = false

    @State private var showsCamera = false
    @State private var showsLibrary = false
    @State private var cameraBlocked = false
    @State private var pickedItem: PhotosPickerItem?
    /// A camera photo waits here until the camera has closed.
    @State private var takenPhoto: UIImage?
    @State private var review: MealReview?
    @State private var photoFailed = false

    @State private var talk = Talk()
    @State private var isTalking = false

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 6)
            DayList(day: day)
        }
        .safeAreaInset(edge: .bottom) { snapBar }
        .background { Backdrop() }
        .onChange(of: today) { old, new in if day == old { day = new } }
        .sheet(isPresented: $showsSettings) { SettingsPage() }
        .sheet(isPresented: $isPickingDay) { dayPicker }
        .sheet(isPresented: $isTalking) { TalkPage(talk: talk) }
        .fullScreenCover(isPresented: $showsCamera, onDismiss: reviewTakenPhoto) {
            CameraPicker { takenPhoto = $0 }.ignoresSafeArea()
        }
        .photosPicker(isPresented: $showsLibrary, selection: $pickedItem, matching: .images)
        .onChange(of: pickedItem) { loadPickedPhoto() }
        .fullScreenCover(item: $review) { review in
            ReviewPage(review: review) { day = today }
        }
        .alert("The camera isn't allowed", isPresented: $cameraBlocked) {
            Button("Choose a photo") { showsLibrary = true }
            Button("Open iPhone Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Turn on Camera for ASTRA Health in iPhone Settings, or pick a photo instead.")
        }
        .alert("That photo couldn't be opened", isPresented: $photoFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try another one.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Button { isPickingDay = true } label: {
                PageHeader(title: dayTitle, subtitle: day.formatted(.dateTime.weekday(.wide).day().month(.wide)))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Choose another day")
            Spacer(minLength: 0)
            RoundButton(symbol: "chevron.left", label: "Previous day") { move(by: -1) }
            RoundButton(symbol: "chevron.right", label: "Next day") { move(by: 1) }
                .disabled(day >= today)
                .opacity(day >= today ? 0.4 : 1)
            RoundButton(symbol: "gearshape", label: "Settings") { showsSettings = true }
        }
    }

    private var dayTitle: String {
        if day == today { return "Today" }
        if day == Calendar.current.date(byAdding: .day, value: -1, to: today) { return "Yesterday" }
        return day.formatted(.dateTime.day().month(.abbreviated))
    }

    private func move(by days: Int) {
        guard let next = Calendar.current.date(byAdding: .day, value: days, to: day), next <= today else { return }
        withAnimation(.smooth) { day = next }
    }

    private var dayPicker: some View {
        DatePicker("Day", selection: Binding(get: { day }, set: {
            day = Calendar.current.startOfDay(for: $0)
            isPickingDay = false
        }), in: ...Date.now, displayedComponents: .date)
            .datePickerStyle(.graphical)
            .padding()
            .presentationDetents([.medium])
    }

    // MARK: Snapping

    private var snapBar: some View {
        HStack(spacing: 12) {
            snapAndTalk
            RoundButton(symbol: "photo.on.rectangle", label: "Choose a photo", size: 64) { showsLibrary = true }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    /// Two buttons in one shape: the pill takes a photo, the circle talks to Astra.
    private var snapAndTalk: some View {
        HStack(spacing: 7) {
            Button { snap() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "camera.fill").font(.system(size: 20, weight: .medium))
                    Text("Snap meal").font(.astra(size: 21, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, minHeight: 64)
                .contentShape(Capsule())
            }
            .accessibilityLabel("Snap meal")
            Button { isTalking = true } label: {
                Image(systemName: "mic.fill").font(.system(size: 23, weight: .medium))
                    .frame(width: 64, height: 64)
                    .contentShape(Circle())
            }
            .accessibilityLabel("Talk to Astra")
        }
        .buttonStyle(Squish())
        .foregroundStyle(Theme.onSolid)
        .background(DropletShape().fill(Theme.solid))
    }

    private func snap() {
        Task {
            if await CameraPicker.isReady() {
                showsCamera = true
            } else if UIImagePickerController.isSourceTypeAvailable(.camera) {
                cameraBlocked = true
            } else {
                showsLibrary = true
            }
        }
    }

    private func reviewTakenPhoto() {
        guard let photo = takenPhoto else { return }
        takenPhoto = nil
        review = MealReview(photo: photo)
    }

    private func loadPickedPhoto() {
        guard let item = pickedItem else { return }
        pickedItem = nil
        Task {
            if let data = try? await item.loadTransferable(type: Data.self), let photo = UIImage(data: data) {
                review = MealReview(photo: photo)
            } else {
                photoFailed = true
            }
        }
    }
}

// MARK: - The day

private struct DayList: View {
    @Environment(\.modelContext) private var context
    @Query private var entries: [MealEntry]
    @Query private var foods: [LibraryFood]
    @Query private var goals: [DailyGoals]
    @State private var editing: MealEntry?
    @State private var opened: Set<Meal> = []
    private let day: Date

    init(day: Date) {
        self.day = day
        let range = Calendar.current.dayRange(of: day)
        let start = range.lowerBound, end = range.upperBound
        _entries = Query(filter: #Predicate { $0.date >= start && $0.date < end }, sort: \.date, order: .reverse)
    }

    var body: some View {
        List {
            TotalsCard(total: entries.reduce(Macros()) { $0 + $1.total }, foods: entries.count,
                       goals: goals.first?.macros ?? Macros()).cardRow()
            if entries.isEmpty {
                GlassCard(cornerRadius: 24, padding: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Nothing logged").font(.astra(size: 16, weight: .semibold))
                        Text("Tell Astra, snap a meal, or tap +1 in My Foods")
                            .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.75))
                    }
                }
                .cardRow()
            }
            ForEach(MealGroup.list(from: entries)) { group in
                let isOpen = opened.contains(group.meal)
                MealCard(group: group, isOpen: isOpen) {
                    withAnimation(.smooth) { opened.formSymmetricDifference([group.meal]) }
                }
                .cardRow()
                if isOpen {
                    ForEach(group.entries) { row(for: $0) }
                    MoveMenu(from: group.meal) { move(group, to: $0) }.cardRow()
                }
            }
        }
        .onChange(of: day) { opened = [] }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Closes by itself if Astra deletes the meal meanwhile.
        .sheet(item: Binding(get: { entries.first { $0 === editing } }, set: { editing = $0 })) { EntryEditor(entry: $0) }
    }

    private func row(for entry: MealEntry) -> some View {
        EntryRow(entry: entry, food: foods.first { $0.id == entry.foodID }) { editing = entry }
            .padding(.leading, 20)
            .cardRow()
            .swipeActions(edge: .trailing) {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    context.delete(entry)
                    context.commit()
                }
            }
    }

    private func move(_ group: MealGroup, to meal: Meal) {
        withAnimation(.smooth) {
            for entry in group.entries { entry.meal = meal }
            context.commit()
            opened.remove(group.meal)
            opened.insert(meal)
        }
    }
}

/// One meal, closed: what it was and what it came to. Tapping shows the foods in it.
private struct MealCard: View {
    let group: MealGroup
    let isOpen: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            GlassCard(cornerRadius: 24, padding: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 14) {
                        Image(systemName: group.meal.symbol)
                            .font(.system(size: 20, weight: .medium))
                            .frame(width: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.meal.title).font(.astra(size: 21, weight: .semibold))
                            Text(group.entries.count == 1 ? "1 food" : "\(group.entries.count) foods")
                                .font(.astra(size: 14)).foregroundStyle(Theme.ink.opacity(0.75))
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(group.total.calories.whole).font(.astra(size: 26, weight: .medium))
                                .contentTransition(.numericText())
                            Text("kcal").font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.75))
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                            .rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                    if isOpen { MacroLine(macros: group.total).padding(.leading, 44) }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isOpen ? "Open" : "Closed")
        .accessibilityHint(isOpen ? "Hides the foods" : "Shows the foods")
    }
}

/// Moves a whole meal, for when it was logged at another time than it was eaten.
private struct MoveMenu: View {
    let from: Meal
    let move: (Meal) -> Void

    var body: some View {
        Menu {
            ForEach(Meal.allCases.filter { $0 != from }) { meal in
                Button(meal.title, systemImage: meal.symbol) { move(meal) }
            }
        } label: {
            Label("Move to another meal", systemImage: "arrow.up.arrow.down")
                .font(.astra(size: 14, weight: .medium)).foregroundStyle(Theme.ink)
                .padding(.horizontal, 16).frame(minHeight: 44)
                .frosted(in: Capsule(), interactive: true)
        }
        .frame(maxWidth: .infinity)
    }
}

/// The day against its goals: a ring for calories and one for each macro.
private struct TotalsCard: View {
    let total: Macros
    let foods: Int
    let goals: Macros
    @State private var editsGoals = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 18) {
                GoalRing(value: total.calories, goal: goals.calories, tint: Measure.calories.tint, width: 14) {
                    GoalPercent(value: total.calories, goal: goals.calories, size: 34)
                }
                .frame(width: 132, height: 132)
                VStack(alignment: .leading, spacing: 2) {
                    Text(total.calories.whole)
                        .font(.astra(size: 46, weight: .light)).tracking(-1)
                        .contentTransition(.numericText())
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(goals.calories > 0 ? "of \(goals.calories.whole) kcal" : "kcal")
                        .font(.astra(size: 15)).foregroundStyle(Theme.ink.opacity(0.7))
                    if goals.calories > 0 {
                        Text(GoalMeter.distance(total.calories, to: goals.calories, unit: "kcal"))
                            .font(.astra(size: 15, weight: .medium)).padding(.top, 4)
                    }
                    Text(foods == 1 ? "1 food" : "\(foods) foods")
                        .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.7))
                }
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 0) {
                macro(.protein)
                macro(.carbs)
                macro(.fat)
            }
            .padding(.vertical, 14)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            if goals == Macros() {
                Button("Set your goals to fill the rings") { editsGoals = true }
                    .font(.astra(size: 15, weight: .medium)).foregroundStyle(Theme.rose)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .buttonStyle(.borderless)
            }
        }
        .foregroundStyle(Theme.ink)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(.paper, radius: 34)
        .animation(.smooth, value: total)
        .sheet(isPresented: $editsGoals) { GoalsEditor() }
    }

    private func macro(_ measure: Measure) -> some View {
        let value = total[keyPath: measure.path], goal = goals[keyPath: measure.path]
        return VStack(spacing: 5) {
            GoalRing(value: value, goal: goal, tint: measure.tint, width: 7) {
                GoalPercent(value: value, goal: goal, size: 16)
            }
            .frame(width: 66, height: 66)
            Text(measure.name).font(.astra(size: 14, weight: .medium))
            Text(goal > 0 ? "\(value.whole) of \(goal.whole) g" : "\(value.whole) g")
                .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.7))
                .contentTransition(.numericText())
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct EntryRow: View {
    let entry: MealEntry
    /// The library food this entry is starred as, if any.
    let food: LibraryFood?
    let onEdit: () -> Void

    private var title: String {
        let name = entry.name.prefix(1).uppercased() + entry.name.dropFirst()
        return entry.count == 1 ? name : "\(name) ×\(entry.count.tidy)"
    }

    var body: some View {
        GlassCard(cornerRadius: 20, padding: 12) {
            HStack(spacing: 10) {
                Button(action: onEdit) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title)
                                .font(.astra(size: 16, weight: .semibold))
                                .lineLimit(2)
                            MacroLine(macros: entry.total)
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(entry.total.calories.tidy).font(.astra(size: 19, weight: .medium))
                            Text("kcal").font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.75))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Edit")
                StarButton(entry: entry, food: food)
            }
        }
    }
}
