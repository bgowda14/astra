import Foundation
import SwiftData

/// Something Astra keeps a copy of.
protocol Synced: PersistentModel {
    static var kind: String { get }
    var syncID: String { get }
    var needsSync: Bool { get set }
    var changedAt: Date { get set }
    var payload: SyncRecord.Payload { get }
}

/// Remembers a deletion until Astra has heard about it.
@Model
final class Removal {
    var kind: String
    var syncID: String
    var changedAt: Date

    init(kind: String, syncID: String) {
        self.kind = kind
        self.syncID = syncID
        self.changedAt = .now
    }
}

extension ModelContext {
    /// Saves what the user just changed and marks it to be sent to Astra.
    @MainActor func commit() {
        let changed = (insertedModelsArray + changedModelsArray).compactMap { $0 as? any Synced }
        let gone = deletedModelsArray.compactMap { $0 as? any Synced }
        for item in changed {
            item.needsSync = true
            item.changedAt = .now
        }
        for item in gone { insert(Removal(kind: type(of: item).kind, syncID: item.syncID)) }
        try? save()
        Syncer.shared.syncNow()
    }
}

/// One record on its way to or from Astra.
struct SyncRecord: Codable {
    struct Payload: Codable {
        var name: String?
        var calories = 0.0
        var protein = 0.0
        var carbs = 0.0
        var fat = 0.0
        var at: Double?
        var count: Double?
        var note: String?
        var foodID: UUID?
        var isCounter: Bool?
        var meal: String?

        enum CodingKeys: String, CodingKey {
            case name, calories, protein, carbs, fat, at, count, note, meal, foodID = "food_id", isCounter = "is_counter"
        }

        init(_ macros: Macros) {
            (calories, protein, carbs, fat) = (macros.calories, macros.protein, macros.carbs, macros.fat)
        }

        var macros: Macros { Macros(calories: calories, protein: protein, carbs: carbs, fat: fat) }
    }

    let kind: String
    let id: String
    let updated: Double
    var deleted = false
    var data: Payload?
}

extension MealEntry: Synced {
    static let kind = "entry"
    var syncID: String { recordID?.uuidString.lowercased() ?? "" }
    var payload: SyncRecord.Payload {
        var data = SyncRecord.Payload(macros)
        data.name = name
        data.at = date.timeIntervalSince1970
        data.count = count
        data.note = note
        data.foodID = foodID
        data.isCounter = isCounter
        data.meal = chosenMeal
        return data
    }
}

extension LibraryFood: Synced {
    static let kind = "food"
    var syncID: String { id.uuidString.lowercased() }
    var payload: SyncRecord.Payload {
        var data = SyncRecord.Payload(macros)
        data.name = name
        return data
    }
}

extension DailyGoals: Synced {
    static let kind = "goals"
    var syncID: String { "goals" }
    var payload: SyncRecord.Payload { SyncRecord.Payload(macros) }
}

/// Keeps this phone and Astra's food diary the same. The phone always works on
/// its own copy; this sends what changed here and fetches what Astra changed.
@MainActor @Observable
final class Syncer {
    static let shared = Syncer()

    private(set) var lastSync: Date?
    private(set) var problem: String?
    private(set) var isSyncing = false

    /// Astra's address, or nil when none was set in Local.xcconfig.
    let server: URL?

    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private var askedAgain = false
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let store: UserDefaults
    /// The last of Astra's revisions this phone has.
    private var revision: Int {
        get { store.integer(forKey: "astraRevision") }
        set { store.set(newValue, forKey: "astraRevision") }
    }

    private static let batch = 200

    init(server: URL? = Syncer.configuredServer, session: URLSession = URLSession(configuration: .ephemeral),
         store: UserDefaults = .standard) {
        self.server = server
        self.session = session
        self.store = store
    }

    func use(_ context: ModelContext) {
        self.context = context
        // Meals from before syncing existed have no number of their own yet.
        for entry in fetch(MealEntry.self) where entry.recordID == nil { entry.recordID = UUID() }
        try? context.save()
    }

    func syncNow() { Task { await sync() } }

    /// One exchange with Astra. Asking while one is running makes it go round once more.
    func sync() async {
        guard let context, let server else { return }
        guard !isSyncing else { askedAgain = true; return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            var more = true
            var wasReset = false
            while more {
                askedAgain = false
                let outgoing = waiting(in: context)
                let reply = try await exchange(Array(outgoing.prefix(Self.batch)), with: server)
                if reply.reset {
                    guard !wasReset else { throw SyncError.unreachable }
                    wasReset = true
                    startOver(in: context)
                    continue
                }
                settle(outgoing.prefix(Self.batch), in: context)
                receive(reply.changes, in: context)
                try context.save()
                revision = reply.rev
                more = askedAgain || outgoing.count > Self.batch
            }
            lastSync = .now
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    // MARK: Sending

    private func fetch<T: PersistentModel>(_ type: T.Type, _ filter: Predicate<T>? = nil) -> [T] {
        (try? context?.fetch(FetchDescriptor<T>(predicate: filter))) ?? []
    }

    private var everything: [any Synced] { fetch(MealEntry.self) + fetch(LibraryFood.self) + fetch(DailyGoals.self) }

    private var unsent: [any Synced] {
        fetch(MealEntry.self, #Predicate { $0.needsSync }) + fetch(LibraryFood.self, #Predicate { $0.needsSync })
            + fetch(DailyGoals.self, #Predicate { $0.needsSync })
    }

    private func waiting(in context: ModelContext) -> [SyncRecord] {
        let removed = fetch(Removal.self).map {
            SyncRecord(kind: $0.kind, id: $0.syncID, updated: $0.changedAt.timeIntervalSince1970, deleted: true)
        }
        return removed + unsent.map {
            SyncRecord(kind: type(of: $0).kind, id: $0.syncID, updated: $0.changedAt.timeIntervalSince1970, data: $0.payload)
        }
    }

    /// Astra has these now, except where the user changed something again meanwhile.
    private func settle(_ sent: ArraySlice<SyncRecord>, in context: ModelContext) {
        let times = Dictionary(sent.map { ($0.kind + $0.id, $0.updated) }, uniquingKeysWith: { $1 })
        for removal in fetch(Removal.self) where times[removal.kind + removal.syncID] != nil { context.delete(removal) }
        for item in unsent where times[type(of: item).kind + item.syncID] == item.changedAt.timeIntervalSince1970 {
            item.needsSync = false
        }
    }

    /// Astra was put back to an older copy: send it everything.
    private func startOver(in context: ModelContext) {
        for item in everything { item.needsSync = true }
        try? context.save()
        revision = 0
    }

    // MARK: Receiving

    private func receive(_ records: [SyncRecord], in context: ModelContext) {
        guard !records.isEmpty else { return }
        let here = Dictionary(everything.map { (type(of: $0).kind + $0.syncID, $0) }, uniquingKeysWith: { $1 })
        let removed = Set(fetch(Removal.self).map { $0.kind + $0.syncID })
        for record in records {
            let key = record.kind + record.id, existing = here[key]
            // Changed or deleted here a moment ago: Astra hears about that next time round.
            if removed.contains(key) || existing?.needsSync == true { continue }
            apply(record, to: existing, in: context)
        }
    }

    private func apply(_ record: SyncRecord, to existing: (any Synced)?, in context: ModelContext) {
        if record.deleted {
            if let existing { context.delete(existing) }
            return
        }
        guard let data = record.data else { return }
        let id = UUID(uuidString: record.id)
        let item: any Synced
        switch record.kind {
        case MealEntry.kind:
            guard let id else { return }
            let entry = existing as? MealEntry ?? new(MealEntry(name: "", macros: Macros()), in: context)
            entry.recordID = id
            entry.date = Date(timeIntervalSince1970: data.at ?? record.updated)
            entry.name = data.name ?? entry.name
            entry.macros = data.macros
            entry.count = data.count ?? 1
            entry.note = data.note ?? ""
            entry.foodID = data.foodID
            entry.isCounter = data.isCounter ?? false
            entry.chosenMeal = data.meal.flatMap(Meal.init)?.rawValue
            item = entry
        case LibraryFood.kind:
            guard let id else { return }
            let food = existing as? LibraryFood ?? new(LibraryFood(id: id, name: "", macros: Macros()), in: context)
            food.name = data.name ?? food.name
            food.macros = data.macros
            item = food
        case DailyGoals.kind:
            let goals = existing as? DailyGoals ?? new(DailyGoals(macros: Macros()), in: context)
            goals.macros = data.macros
            item = goals
        default: return
        }
        item.needsSync = false
        item.changedAt = Date(timeIntervalSince1970: record.updated)
    }

    private func new<T: PersistentModel>(_ item: T, in context: ModelContext) -> T {
        context.insert(item)
        return item
    }

    // MARK: The connection

    private struct Outgoing: Encodable { let since: Int; let changes: [SyncRecord] }
    private struct Reply: Decodable { let reset: Bool; let rev: Int; let changes: [SyncRecord] }
    private struct Refusal: Decodable { let error: String }

    enum SyncError: LocalizedError {
        case unreachable, refused(String)

        var errorDescription: String? {
            switch self {
            case .unreachable: "Can't reach Astra. Check that Tailscale is on here and the Linux laptop is running."
            case .refused(let reason): "Astra said no: \(reason)"
            }
        }
    }

    private func exchange(_ changes: [SyncRecord], with server: URL) async throws -> Reply {
        var request = URLRequest(url: server.appending(path: "me/food/sync"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Outgoing(since: revision, changes: changes))
        guard let (data, response) = try? await session.data(for: request) else { throw SyncError.unreachable }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data) { return reply }
        let reason = (try? JSONDecoder().decode(Refusal.self, from: data))?.error
        throw SyncError.refused(reason ?? "error \(status)")
    }

    nonisolated static var configuredServer: URL? {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["ASTRA_HEALTH_SERVER"] { return URL(string: test) }
        #endif
        #if targetEnvironment(simulator)
        return nil   // so test meals never reach the real diary
        #else
        let host = (Bundle.main.object(forInfoDictionaryKey: "AstraServerHost") as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        return host.isEmpty ? nil : URL(string: "http://\(host):8000")
        #endif
    }
}
