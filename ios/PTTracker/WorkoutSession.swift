import Foundation

enum WorkoutLogStatus: String, Codable, Sendable {
    case completed, partial, skipped
}

enum WorkoutEntrySource: String, Codable, Sendable {
    case voice, typed
}

enum WorkoutEnd: String, Codable, Sendable {
    case user, auto
}

struct WorkoutValues: Codable, Equatable, Sendable {
    var reps: Int?
    var durationSeconds: Int?
    var eachSide: Bool?
    var bandResistance: String?
    var weightValue: Double?
    var weightUnit: WeightUnit?
    var pain: Int?
    var note: String?

    var quantity: Int? { durationSeconds ?? reps }

    var resistance: String? {
        if let weightValue, let weightUnit { return "\(weightValue.formatted()) \(weightUnit.rawValue)" }
        return bandResistance
    }

    var quantityText: String? {
        if let durationSeconds { return "\(durationSeconds) sec" }
        if let reps { return "\(reps) reps" }
        return nil
    }

    func applying(_ patch: Self) -> Self {
        var result = self
        if let reps = patch.reps { result.reps = reps }
        if let duration = patch.durationSeconds { result.durationSeconds = duration }
        if let sides = patch.eachSide { result.eachSide = sides }
        if let band = patch.bandResistance { result.bandResistance = band }
        if let weight = patch.weightValue, let unit = patch.weightUnit {
            result.weightValue = weight
            result.weightUnit = unit
        }
        if let pain = patch.pain { result.pain = pain }
        if let note = patch.note { result.note = note }
        return result
    }
}

struct WorkoutSet: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    let index: Int
    var values = WorkoutValues()
    var previousQuantity: Int?
    var skipped = false
    var source: WorkoutEntrySource = .typed
    var audioID: UUID?
    let performedAt: Date

    func isShort(for item: RoutineItem) -> Bool {
        guard !skipped, let target = item.workoutTarget else { return false }
        return (values.quantity ?? 0) < target
    }
}

struct WorkoutMove: Codable, Equatable, Sendable {
    let itemID: UUID
    var logID = UUID()
    var sets: [Int: WorkoutSet] = [:]
    var symptoms: [String] = []
    var touchedAt: Date?

    var orderedSets: [WorkoutSet] { sets.values.sorted { $0.index < $1.index } }
    var doneSets: [WorkoutSet] { orderedSets.filter { !$0.skipped } }

    func nextSet(for item: RoutineItem) -> Int {
        (1...item.workoutSetCount).first { sets[$0] == nil } ?? ((sets.keys.max() ?? 0) + 1)
    }

    func isHandled(for item: RoutineItem) -> Bool {
        item.isComplete || (1...item.workoutSetCount).allSatisfy { sets[$0] != nil }
    }

    func status(for item: RoutineItem) -> WorkoutLogStatus {
        if doneSets.isEmpty, !sets.isEmpty { return .skipped }
        if doneSets.count >= item.workoutSetCount, sets.values.allSatisfy({ !$0.skipped }) { return .completed }
        return .partial
    }

    func resultLabel(for item: RoutineItem) -> String {
        if item.isComplete, sets.isEmpty { return "Already logged" }
        if status(for: item) == .skipped { return "Skipped" }
        let short = doneSets.count { $0.isShort(for: item) }
        if doneSets.count < item.workoutSetCount { return "\(doneSets.count) of \(item.workoutSetCount)" }
        return short > 0 ? "\(short) short" : "Done"
    }

    var symptomText: String? { symptoms.isEmpty ? nil : symptoms.joined(separator: "; ") }
}

extension RoutineItem {
    var workoutSetCount: Int { max(1, min(targetSets ?? 1, Int(Int16.max))) }
    var workoutMode: TrackingMode { exercise.trackingMode ?? (targetDurationSeconds == nil ? .reps : .duration) }
    var workoutTarget: Int? { workoutMode == .duration ? targetDurationSeconds : targetReps }

    var workoutTargetText: String {
        var parts: [String] = []
        if let workoutTarget {
            parts.append("\(workoutSetCount) × \(workoutTarget)\(workoutMode == .duration ? " sec" : "")")
        } else {
            parts.append("\(workoutSetCount) \(workoutSetCount == 1 ? "set" : "sets")")
        }
        if let targetBandResistance, !targetBandResistance.isEmpty { parts.append(targetBandResistance) }
        if let targetWeightValue, let targetWeightUnit { parts.append("\(targetWeightValue.formatted()) \(targetWeightUnit.rawValue)") }
        return parts.joined(separator: " · ")
    }

    var spokenWorkoutTarget: String {
        let count = "\(workoutSetCount) \(workoutSetCount == 1 ? "set" : "sets")"
        var parts = [workoutTarget.map { "\(count) of \($0)\(workoutMode == .duration ? " seconds" : "")" } ?? count]
        if let targetBandResistance, !targetBandResistance.isEmpty { parts.append(targetBandResistance) }
        if let targetWeightValue, let targetWeightUnit { parts.append("\(targetWeightValue.formatted()) \(targetWeightUnit.rawValue)") }
        return parts.joined(separator: ", ")
    }

    var manualWorkoutValues: WorkoutValues {
        WorkoutValues(
            reps: workoutMode == .reps ? targetReps : nil,
            durationSeconds: workoutMode == .duration ? targetDurationSeconds : nil,
            bandResistance: targetBandResistance, weightValue: targetWeightValue, weightUnit: targetWeightUnit
        )
    }
}

struct WorkoutHeader: Codable, Sendable {
    let id: UUID
    let routine: Routine
    let day: String
    let startedAt: Date
    let firstItemID: UUID
    let logIDs: [UUID: UUID]
}

struct WorkoutCapture: Identifiable, Codable, Equatable, Sendable {
    enum Disposition: String, Codable, Sendable { case pending, applied, failed, kept, resolved, noted, canceled }

    let id: UUID
    var itemID: UUID
    let startedAt: Date
    var transcript: String?
    var interpretation: WorkoutInterpretation?
    var disposition: Disposition = .pending
}

struct WorkoutReceipt: Codable, Sendable {
    let title: String
    var spoken: String?
    var notes: [String] = []
    var itemID: UUID?
    var indexes: [Int] = []
    var kind: Kind = .action
    var audioID: UUID?

    enum Kind: String, Codable, Sendable { case action, failure, kept, info }
}

struct WorkoutSafety: Codable, Equatable, Sendable {
    let itemID: UUID
    let text: String
    let redFlag: Bool
}

enum WorkoutPhase: String, Codable, Sendable { case active, paused, review }

struct WorkoutAction: Codable, Sendable {
    let moves: [WorkoutMove]
    let receipt: WorkoutReceipt
    var safety: WorkoutSafety?
}

enum WorkoutEvent: Codable, Sendable {
    case action(WorkoutAction, WorkoutCapture?)
    case undo(WorkoutCapture?)
    case navigate(UUID)
    case phase(WorkoutPhase)
    case checkpoint
    case safetyDismissed
    case capture(WorkoutCapture, receipt: WorkoutReceipt?)
    case saveRequested(WorkoutEnd)
}

struct WorkoutJournalEntry: Codable, Sendable {
    let date: Date
    let event: WorkoutEvent
}

struct WorkoutDraft: Identifiable, Sendable {
    let header: WorkoutHeader
    private(set) var entryCount = 0
    private(set) var moves: [UUID: WorkoutMove]
    private(set) var captures: [UUID: WorkoutCapture] = [:]
    private(set) var currentID: UUID
    private(set) var receipt: WorkoutReceipt?
    private(set) var safety: WorkoutSafety?
    private(set) var phase: WorkoutPhase = .active
    private(set) var saveRequest: (WorkoutEnd, Date)?
    private(set) var activeSince: Date?
    private(set) var accumulatedTime: TimeInterval = 0
    private(set) var pausedAt: Date?
    private(set) var lastEventAt: Date
    private var undoStack: [([WorkoutMove], WorkoutReceipt?, WorkoutSafety?)] = []
    private var lastActionReceipt: WorkoutReceipt?

    init(header: WorkoutHeader, entries: [WorkoutJournalEntry] = []) {
        self.header = header
        currentID = header.firstItemID
        activeSince = header.startedAt
        lastEventAt = header.startedAt
        moves = Dictionary(uniqueKeysWithValues: header.routine.routineItems.map { ($0.id, WorkoutMove(itemID: $0.id, logID: header.logIDs[$0.id] ?? UUID())) })
        for entry in entries { apply(entry) }
    }

    var id: UUID { header.id }
    var items: [RoutineItem] { header.routine.routineItems }
    var current: RoutineItem { items.first { $0.id == currentID } ?? items[0] }
    var canUndo: Bool { !undoStack.isEmpty }
    var lastAction: WorkoutReceipt? { lastActionReceipt }
    var setCount: Int { moves.values.reduce(0) { $0 + $1.doneSets.count } }
    var loggedMoveCount: Int { moves.values.count { !$0.doneSets.isEmpty } }
    var handledCount: Int { items.count { move($0).isHandled(for: $0) } }
    var skippedCount: Int { items.count { move($0).status(for: $0) == .skipped } }
    var symptomCount: Int { moves.values.count { !$0.symptoms.isEmpty } }
    var keptCaptures: [WorkoutCapture] {
        captures.values.filter { $0.disposition == .kept }
            .sorted { $0.startedAt < $1.startedAt }
    }

    func elapsed(at date: Date) -> TimeInterval {
        accumulatedTime + (activeSince.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    func move(_ item: RoutineItem) -> WorkoutMove { moves[item.id] ?? WorkoutMove(itemID: item.id) }

    func nextPending(after itemID: UUID) -> RoutineItem? {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return nil }
        let candidates = Array(items.dropFirst(index + 1)) + Array(items.prefix(index))
        return candidates.first { !move($0).isHandled(for: $0) }
    }

    mutating func apply(_ entry: WorkoutJournalEntry) {
        entryCount += 1
        switch entry.event {
        case let .action(action, capture):
            undoStack.append((action.moves.compactMap { moves[$0.itemID] }, lastActionReceipt, safety))
            for move in action.moves { moves[move.itemID] = move }
            receipt = action.receipt
            lastActionReceipt = action.receipt
            if let symptom = action.safety { safety = symptom }
            if let capture { captures[capture.id] = capture }
        case .undo(let capture):
            if let (oldMoves, oldReceipt, oldSafety) = undoStack.popLast() {
                for move in oldMoves { moves[move.itemID] = move }
                lastActionReceipt = oldReceipt
                safety = oldSafety
                receipt = WorkoutReceipt(title: "Undid the last action", spoken: "Undone.", kind: .info)
            }
            if let capture { captures[capture.id] = capture }
        case .navigate(let itemID):
            currentID = itemID
        case .phase(let nextPhase):
            if phase != nextPhase {
                accumulatedTime = elapsed(at: entry.date)
                phase = nextPhase
                activeSince = nextPhase == .active ? entry.date : nil
                pausedAt = nextPhase == .paused ? entry.date : nil
            }
        case .checkpoint:
            break
        case .safetyDismissed:
            safety = nil
        case let .capture(capture, newReceipt):
            captures[capture.id] = capture
            if let newReceipt { receipt = newReceipt }
        case .saveRequested(let end):
            saveRequest = (end, end == .auto ? lastEventAt : entry.date)
        }
        lastEventAt = entry.date
    }
}

struct SavedWorkout: Codable, Sendable {
    let id: UUID
    let day: String
    let completedAt: Date
    let elapsed: TimeInterval
    let loggedMoves: Int
    let totalMoves: Int
    let sets: Int
    let symptoms: Int

    init(draft: WorkoutDraft, completedAt: Date) {
        id = draft.id
        day = draft.header.day
        self.completedAt = completedAt
        elapsed = draft.elapsed(at: completedAt)
        loggedMoves = draft.loggedMoveCount
        totalMoves = draft.items.count
        sets = draft.setCount
        symptoms = draft.symptomCount
    }
}

struct WorkoutStore: Sendable {
    let directory: URL

    init(owner: String, base: URL = URL.applicationSupportDirectory) {
        directory = base.appending(path: "WorkoutSessions/\(owner.lowercased())", directoryHint: .isDirectory)
    }

    func start(routine: Routine, first: RoutineItem, at date: Date) throws -> WorkoutDraft {
        let header = WorkoutHeader(
            id: UUID(), routine: routine, day: LocalDateKey.string(for: date),
            startedAt: date, firstItemID: first.id,
            logIDs: Dictionary(uniqueKeysWithValues: routine.routineItems.map { ($0.id, UUID()) })
        )
        try write(header, to: sessionDirectory(header.id).appending(path: "header.json"))
        return WorkoutDraft(header: header)
    }

    func drafts() throws -> [WorkoutDraft] {
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .compactMap { folder in
                if FileManager.default.fileExists(atPath: folder.appending(path: "saved.json").path(percentEncoded: false)) { return nil }
                let headerURL = folder.appending(path: "header.json")
                guard FileManager.default.fileExists(atPath: headerURL.path(percentEncoded: false)) else { return nil }
                let header = try read(WorkoutHeader.self, from: headerURL)
                let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "event" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    .map { try read(WorkoutJournalEntry.self, from: $0) }
                return WorkoutDraft(header: header, entries: entries)
            }
            .sorted { $0.header.startedAt < $1.header.startedAt }
    }

    func append(_ event: WorkoutEvent, to draft: inout WorkoutDraft, at date: Date = .now) throws {
        let entry = WorkoutJournalEntry(date: date, event: event)
        let name = String(format: "%010d.event", draft.entryCount)
        try write(entry, to: sessionDirectory(draft.id).appending(path: name))
        draft.apply(entry)
    }

    func markSaved(_ summary: SavedWorkout) throws {
        try write(summary, to: sessionDirectory(summary.id).appending(path: "saved.json"))
    }

    func saved(on day: String) throws -> SavedWorkout? {
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else { return nil }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .compactMap { folder -> SavedWorkout? in
                let url = folder.appending(path: "saved.json")
                guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
                return try read(SavedWorkout.self, from: url)
            }
            .filter { $0.day == day }
            .max { $0.completedAt < $1.completedAt }
    }

    func discard(_ id: UUID) throws {
        try FileManager.default.removeItem(at: sessionDirectory(id))
    }

    func audioURL(_ recording: UUID, in session: UUID) -> URL {
        sessionDirectory(session).appending(path: "\(recording.uuidString.lowercased()).m4a")
    }

    private func sessionDirectory(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
}
