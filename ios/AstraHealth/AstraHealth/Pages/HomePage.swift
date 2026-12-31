import PhotosUI
import SwiftData
import SwiftUI

/// One day's meals with running totals, and the big button.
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
            DropletButton(title: "Snap meal", symbol: "camera.fill", height: 64) { snap() }
            RoundButton(symbol: "photo.on.rectangle", label: "Choose a photo", size: 64) { showsLibrary = true }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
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

    init(day: Date) {
        let range = Calendar.current.dayRange(of: day)
        let start = range.lowerBound, end = range.upperBound
        _entries = Query(filter: #Predicate { $0.date >= start && $0.date < end }, sort: \.date, order: .reverse)
    }

    var body: some View {
        List {
            TotalsCard(total: entries.reduce(Macros()) { $0 + $1.total }, meals: entries.count,
                       goals: goals.first?.macros ?? Macros()).cardRow()
            if entries.isEmpty {
                GlassCard(cornerRadius: 24, padding: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Nothing logged").font(.astra(size: 16, weight: .semibold))
                        Text("Snap a meal, or tap +1 in My Foods")
                            .font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.75))
                    }
                }
                .cardRow()
            }
            ForEach(entries) { entry in
                EntryRow(entry: entry, food: foods.first { $0.id == entry.foodID }) { editing = entry }
                    .cardRow()
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            context.delete(entry)
                            context.commit()
                        }
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Closes by itself if Astra deletes the meal meanwhile.
        .sheet(item: Binding(get: { entries.first { $0 === editing } }, set: { editing = $0 })) { EntryEditor(entry: $0) }
    }
}

private struct TotalsCard: View {
    let total: Macros
    let meals: Int
    let goals: Macros

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .lastTextBaseline, spacing: 8) {
                Text(total.calories.formatted(.number.precision(.fractionLength(0))))
                    .font(.astra(size: 76, weight: .light)).tracking(-2)
                    .padding(.trailing, 4)
                    .contentTransition(.numericText())
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(meals == 1 ? "kcal from\n1 entry" : "kcal from\n\(meals) entries")
                    .font(.astra(size: 15)).foregroundStyle(Theme.ink.opacity(0.7))
            }
            .frame(height: 72)
            HStack(spacing: 0) {
                macro(.protein)
                macro(.carbs)
                macro(.fat)
            }
            .padding(14)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .foregroundStyle(Theme.ink)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(.paper, radius: 34)
        .animation(.smooth, value: total)
    }

    private func macro(_ measure: Measure) -> some View {
        let goal = goals[keyPath: measure.path]
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Circle().fill(measure.tint).frame(width: 8, height: 8)
                Text(measure.name).font(.astra(size: 13)).foregroundStyle(Theme.ink.opacity(0.7))
            }
            Text("\(total[keyPath: measure.path].whole) g")
                .font(.astra(size: 22, weight: .medium))
                .contentTransition(.numericText())
            if goal > 0 {
                Text("of \(goal.whole) g").font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct EntryRow: View {
    let entry: MealEntry
    /// The library food this entry is starred as, if any.
    let food: LibraryFood?
    let onEdit: () -> Void

    var body: some View {
        GlassCard(cornerRadius: 24, padding: 14) {
            HStack(spacing: 10) {
                Button(action: onEdit) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.count == 1 ? entry.name : "\(entry.name) ×\(entry.count.tidy)")
                                .font(.astra(size: 16, weight: .semibold))
                                .lineLimit(2)
                            MacroLine(macros: entry.total)
                            Text(entry.date.formatted(date: .omitted, time: .shortened))
                                .font(.astra(size: 12)).foregroundStyle(Theme.ink.opacity(0.75))
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(entry.total.calories.tidy).font(.astra(size: 22, weight: .medium))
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
