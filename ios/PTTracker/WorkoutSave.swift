import Foundation

struct WorkoutSave: Sendable {
    struct Move: Sendable {
        let log: ExerciseLog
        let sets: [WorkoutSet]
    }

    let id: UUID
    let routineID: UUID
    let startedAt: Date
    let completedAt: Date
    let endedBy: WorkoutEnd
    let moves: [Move]
    let captures: [WorkoutCapture]
    let store: WorkoutStore

    init(draft: WorkoutDraft, end: WorkoutEnd, completedAt: Date, store: WorkoutStore) {
        id = draft.id
        routineID = draft.header.routine.id
        startedAt = draft.header.startedAt
        self.completedAt = completedAt
        endedBy = end
        self.store = store
        captures = draft.captures.values.sorted { $0.startedAt < $1.startedAt }
        moves = draft.items.compactMap { item in
            let move = draft.move(item)
            let pending = draft.captures.values
                .filter { $0.itemID == item.id && [.kept, .pending, .noted].contains($0.disposition) }
                .sorted { $0.startedAt < $1.startedAt }
            guard let performedAt = move.orderedSets.map(\.performedAt).min() ?? move.touchedAt ?? pending.first?.startedAt else {
                return nil
            }
            let values = move.doneSets.map(\.values)
            let notes = move.orderedSets.compactMap { set in set.values.note.map { "Set \(set.index): \($0)" } }
                + pending.map { $0.transcript.map { "Kept for review: \($0)" } ?? "Kept for review: voice recording" }
            let log = ExerciseLog(
                id: move.logID, exerciseID: item.exercise.id, exerciseName: item.exercise.name, performedAt: performedAt,
                setsCompleted: values.isEmpty ? nil : values.count,
                repsPerSet: values.uniform(\.reps), durationSeconds: values.uniform(\.durationSeconds),
                bandResistance: values.uniform(\.bandResistance), weightValue: values.uniform(\.weightValue),
                weightUnit: values.uniform(\.weightValue) == nil ? nil : values.uniform(\.weightUnit),
                painAfter: values.compactMap(\.pain).max(),
                notes: notes.isEmpty ? nil : notes.joined(separator: "\n"),
                hasAudio: draft.captures.values.contains { $0.itemID == item.id },
                routineItemID: item.id, sessionID: draft.id, status: move.status(for: item),
                symptomText: move.symptomText,
                setResults: move.orderedSets.map { set in
                    ExerciseSetResult(index: set.index, skipped: set.skipped, reps: set.values.reps,
                                      seconds: set.values.durationSeconds, bandResistance: set.values.bandResistance,
                                      weightValue: set.values.weightValue, weightUnit: set.values.weightUnit)
                }
            )
            return Move(log: log, sets: move.orderedSets)
        }
    }

    func audioURL(_ capture: WorkoutCapture) -> URL { store.audioURL(capture.id, in: id) }
}

private extension Array where Element == WorkoutValues {
    func uniform<Value: Equatable>(_ keyPath: KeyPath<WorkoutValues, Value?>) -> Value? {
        guard let first = first?[keyPath: keyPath], allSatisfy({ $0[keyPath: keyPath] == first }) else { return nil }
        return first
    }
}
