import Network
import SwiftUI

enum WorkoutMicState: Equatable {
    case ready, opening, listening, answering, thinking, failed
}

enum WorkoutSheet: Identifiable, Equatable {
    case moves, safety, discard, pauseExpired
    case manual(UUID, Int, UUID?)
    case edit(UUID)

    var id: String {
        switch self {
        case .moves: "moves"
        case .safety: "safety"
        case .discard: "discard"
        case .pauseExpired: "pause-expired"
        case let .manual(item, set, _): "manual-\(item)-\(set)"
        case .edit(let item): "edit-\(item)"
        }
    }
}

struct WorkoutQuestion {
    enum Choice {
        case commands([WorkoutCommand])
        case edit(UUID, Int, UUID?)
        case dismiss
    }

    let text: String
    let options: [(String, Choice)]
    var capture: WorkoutCapture?
}

struct WorkoutPreview {
    var chips: [String] = []
    var notes: [String] = []
}

enum WorkoutCountdownDestination: Equatable {
    case move(RoutineItem)
    case review
}

@MainActor
final class WorkoutController: ObservableObject {
    @Published var sheet: WorkoutSheet?
    @Published private(set) var mic: WorkoutMicState = .ready
    @Published private(set) var level: Double = 0
    static let reviewSeconds: TimeInterval = 10
    @Published private(set) var countdownDestination: WorkoutCountdownDestination?
    @Published private(set) var countdownDeadline: Date?
    @Published private(set) var pausedCountdown: TimeInterval?
    @Published private(set) var answerDeadline: Date?
    @Published private(set) var thinkingSince: Date?
    @Published private(set) var question: WorkoutQuestion?
    @Published private(set) var preview: WorkoutPreview?
    @Published private(set) var offline = false
    @Published var showTip = false

    let app: AppModel
    let initial: WorkoutDraft
    private var lastVisibleDraft: WorkoutDraft
    private let audio = WorkoutVoiceIO()
    private let transcriber = VoiceLogTranscriber()
    private let monitor = NWPathMonitor()
    private var operation: Task<Void, Never>?
    private var meter: Task<Void, Never>?
    private var autoAdvance: Task<Void, Never>?
    private var pauseTimeout: Task<Void, Never>?
    private var isScrolling = false
    private var isPlaying = false
    private var capture: WorkoutCapture?
    private var generation = UUID()
    private var acceptingAnswers = false
    private var startedWithHold = false
    private var returnToEdit: UUID?
    private var lastSheet: WorkoutSheet?

    init(app: AppModel, draft: WorkoutDraft) {
        self.app = app
        initial = draft
        lastVisibleDraft = draft
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor [weak self] in self?.offline = offline }
        }
        monitor.start(queue: DispatchQueue(label: "motionlog.workout.network"))
    }

    deinit { monitor.cancel() }

    var draft: WorkoutDraft {
        if let current = app.workoutDraft, current.id == initial.id { lastVisibleDraft = current }
        return lastVisibleDraft
    }
    var currentMove: WorkoutMove { draft.move(draft.current) }
    var canInteract: Bool { !app.isSavingWorkout && draft.saveRequest == nil }
    var focusID: UUID? {
        if case .edit(let item) = sheet { return item }
        return nil
    }

    func appear(openReview: Bool, isNew: Bool) {
        UIApplication.shared.isIdleTimerDisabled = true
        if openReview || draft.saveRequest != nil {
            review()
        } else if draft.safety != nil {
            sheet = .safety
        } else if draft.phase == .paused {
            schedulePauseReminder()
        } else if draft.phase == .review {
            return
        } else if isNew {
            showTip = !UserDefaults.standard.bool(forKey: "did-see-workout-mic-tip")
            audio.speak("\(draft.current.exercise.name). \(draft.current.spokenWorkoutTarget).")
        }
    }

    func disappeared() {
        UIApplication.shared.isIdleTimerDisabled = false
        pauseTimeout?.cancel()
        cancelAudio(keepForReview: true)
        cancelCountdown()
        if app.workoutDraft?.id == initial.id, draft.phase == .active {
            _ = app.recordWorkoutEvent(.phase(.paused))
        }
    }

    func backgrounded() {
        guard canInteract else { return }
        if draft.phase == .active { pause() }
        else { cancelAudio(keepForReview: true) }
    }

    func open(_ next: WorkoutSheet) {
        guard canInteract else { return }
        cancelAudio(keepForReview: true)
        freezeCountdown()
        if case .manual = next, case .edit(let item) = sheet {
            returnToEdit = item
        }
        lastSheet = next
        sheet = next
    }

    func sheetDismissed() {
        if case .safety = lastSheet, draft.safety != nil {
            sheet = .safety
            return
        }
        if sheet == nil, question == nil {
            if [.opening, .listening, .answering, .thinking].contains(mic) { cancelAudio(keepForReview: true) }
            if let item = returnToEdit {
                returnToEdit = nil
                open(.edit(item))
                return
            }
            resumeCountdown()
        }
    }

    func showManual(item: RoutineItem? = nil, index: Int? = nil, audioID: UUID? = nil) {
        let item = item ?? draft.current
        open(.manual(item.id, index ?? draft.move(item).nextSet(for: item), audioID))
    }

    func editReceipt(_ receipt: WorkoutReceipt) {
        guard let id = receipt.itemID, let item = draft.items.first(where: { $0.id == id }) else {
            showManual(audioID: receipt.audioID)
            return
        }
        if receipt.indexes.count == 1 {
            showManual(item: item, index: receipt.indexes[0], audioID: receipt.audioID)
        } else if receipt.kind == .kept || receipt.kind == .failure {
            showManual(item: item, audioID: receipt.audioID)
        } else {
            open(.edit(id))
        }
    }

    func saveManual(item: RoutineItem, index: Int, values: WorkoutValues, audioID: UUID?) {
        guard canInteract, (1...Int(Int16.max)).contains(index) else { return }
        let date = Date.now
        var move = draft.move(item)
        let previous = move.sets[index]
        var set = previous ?? WorkoutSet(index: index, performedAt: date)
        if !set.skipped, let old = set.values.quantity, old != values.quantity { set.previousQuantity = old }
        set.values = values
        set.skipped = false
        set.source = .typed
        set.audioID = audioID ?? set.audioID
        move.sets[index] = set
        move.touchedAt = move.touchedAt ?? date
        var capture = audioID.flatMap { draft.captures[$0] }
        capture?.disposition = .resolved
        let receipt = makeReceipt(item: item, sets: [set], correction: previous?.skipped == false)
        var safety: WorkoutSafety?
        let symptom = values.note.flatMap(WorkoutInterpreter.symptom)
        let text: String?
        if let symptom { text = symptom.symptom }
        else if let pain = values.pain, pain >= 5, pain != previous?.values.pain { text = "Pain \(pain)/10" }
        else { text = nil }
        if let text {
            move.symptoms.append(text)
            safety = WorkoutSafety(itemID: item.id, text: text, redFlag: symptom?.redFlag == true)
        }
        let action = WorkoutAction(moves: [move], receipt: receipt, safety: safety)
        let wasEdit = returnToEdit != nil
        if app.recordWorkoutEvent(.action(action, capture)) {
            sheet = nil
            if safety != nil {
                returnToEdit = nil
                afterCommit(action, allowAdvance: false)
            } else if !wasEdit {
                afterCommit(action, allowAdvance: previous == nil)
            }
        }
    }

    func saveReviewEdit(item: RoutineItem, replacements: [WorkoutSet], symptomText: String?) {
        var move = draft.move(item)
        let wasHandled = move.isHandled(for: item)
        let cleaned = symptomText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let symptomChanged = cleaned != (move.symptomText ?? "")
        guard !replacements.isEmpty || symptomChanged else { sheet = nil; return }
        let date = Date.now
        var newSafety: WorkoutSafety?
        if symptomChanged { move.symptoms = cleaned.isEmpty ? [] : [cleaned] }
        if symptomChanged, !cleaned.isEmpty {
            let redFlag = WorkoutInterpreter.symptom(in: cleaned)?.redFlag == true
            newSafety = WorkoutSafety(itemID: item.id, text: cleaned, redFlag: redFlag)
        }
        for var set in replacements {
            let previous = move.sets[set.index]
            if let old = previous?.values.quantity, old != set.values.quantity { set.previousQuantity = old }
            if let note = set.values.note, note != previous?.values.note, let reported = WorkoutInterpreter.symptom(in: note),
               let text = reported.symptom {
                if !move.symptoms.contains(text) { move.symptoms.append(text) }
                if newSafety == nil || reported.redFlag == true {
                    newSafety = WorkoutSafety(itemID: item.id, text: text, redFlag: reported.redFlag == true)
                }
            }
            set.source = .typed
            move.sets[set.index] = set
            if let pain = set.values.pain, pain >= 5, pain != previous?.values.pain, newSafety == nil {
                let message = "Pain \(pain)/10"
                move.symptoms.append(message)
                newSafety = WorkoutSafety(itemID: item.id, text: message, redFlag: false)
            }
        }
        if move.touchedAt == nil { move.touchedAt = date }
        let receipt = makeReceipt(item: item, sets: replacements, correction: true)
        let action = WorkoutAction(moves: [move], receipt: receipt, safety: newSafety)
        if app.recordWorkoutEvent(.action(action, nil)) {
            sheet = nil
            afterCommit(action, allowAdvance: !wasHandled)
        }
    }

    func keepAsNote(_ recording: WorkoutCapture, for item: RoutineItem) {
        var updated = recording
        // Retaining the clip as a note leaves it attached to that move at final save.
        updated.disposition = .noted
        _ = app.recordWorkoutEvent(.capture(updated, receipt: nil))
    }

    func play(_ id: UUID) {
        cancelAudio(keepForReview: true)
        guard let url = app.workoutAudioURL(id) else { return }
        freezeCountdown()
        isPlaying = true
        do {
            try audio.play(url) { [weak self] in
                self?.isPlaying = false
                self?.resumeCountdown()
            }
        } catch {
            isPlaying = false
            app.workoutError = "This recording couldn’t be played."
            resumeCountdown()
        }
    }

    func moveRelative(_ delta: Int) {
        guard let index = draft.items.firstIndex(where: { $0.id == draft.currentID }) else { return }
        let next = index + delta
        guard draft.items.indices.contains(next) else {
            audio.speak(delta > 0 ? "This is the last move." : "This is the first move.")
            resumeCountdown()
            return
        }
        navigate(draft.items[next])
    }

    func navigate(_ item: RoutineItem) {
        guard canInteract else { return }
        cancelAudio(keepForReview: true)
        clearQuestion()
        cancelCountdown()
        sheet = nil
        guard app.recordWorkoutEvent(.navigate(item.id)) else { return }
        audio.speak("\(item.exercise.name). \(item.spokenWorkoutTarget).")
    }

    func skip(_ item: RoutineItem, remaining: Bool) {
        execute(WorkoutInterpretation([WorkoutCommand(intent: .skip, itemID: item.id, operation: remaining ? .remaining : .whole)]), capture: nil)
    }

    func pause() {
        guard canInteract else { return }
        cancelAudio(keepForReview: true)
        clearQuestion()
        freezeCountdown()
        sheet = nil
        if app.recordWorkoutEvent(.phase(.paused)) { schedulePauseReminder() }
    }

    private func schedulePauseReminder() {
        pauseTimeout?.cancel()
        guard let pausedAt = draft.pausedAt else { return }
        let remaining = max(0, 1800 - Date.now.timeIntervalSince(pausedAt))
        pauseTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard let self, !Task.isCancelled, draft.phase == .paused, draft.safety == nil else { return }
            sheet = .pauseExpired
        }
    }

    func resume() {
        guard canInteract else { return }
        if !app.recordWorkoutEvent(.phase(.active)) { return }
        pauseTimeout?.cancel()
        if draft.safety != nil { sheet = .safety }
        else { resumeCountdown() }
    }

    func review() {
        pauseTimeout?.cancel()
        cancelAudio(keepForReview: true)
        clearQuestion()
        cancelCountdown()
        if draft.safety != nil { _ = app.recordWorkoutEvent(.safetyDismissed) }
        if draft.phase != .review { _ = app.recordWorkoutEvent(.phase(.review)) }
        sheet = nil
    }

    func askDiscard() {
        open(.discard)
    }

    func prepareForSave() {
        cancelAudio(keepForReview: true)
        clearQuestion()
    }

    func applyInterpretation(_ interpretation: WorkoutInterpretation, recording: WorkoutCapture? = nil) {
        execute(interpretation, capture: recording)
    }

    func speakSummary() {
        cancelAudio(keepForReview: true)
        audio.speak("\(draft.loggedMoveCount) of \(draft.items.count) moves, \(draft.setCount) sets. \(draft.skippedCount) skipped, \(draft.symptomCount) symptoms.", force: true)
    }

    func undo(recording: WorkoutCapture? = nil) {
        clearQuestion()
        cancelCountdown()
        guard draft.canUndo else {
            if let recording { _ = app.recordWorkoutEvent(.capture(recording, receipt: nil)) }
            audio.speak("Nothing to undo.")
            return
        }
        if app.recordWorkoutEvent(.undo(recording)) { audio.speak("Undone.") }
    }

    func stay() { cancelCountdown() }

    func continueAfterSymptom() {
        let next = draft.safety.flatMap { draft.nextPending(after: $0.itemID) }
        cancelAudio(keepForReview: true)
        guard app.recordWorkoutEvent(.safetyDismissed) else { return }
        sheet = nil
        if draft.phase == .review { return }
        if let next { navigate(next) }
        else if draft.handledCount == draft.items.count { startCountdown(for: draft.current) }
        else { audio.speak("No moves left.") }
    }

    func keepPausedAfterSymptom() {
        guard app.recordWorkoutEvent(.safetyDismissed) else { return }
        pause()
    }

    func tapMic(answer: Bool = false) {
        switch mic {
        case .listening, .answering: finishRecording()
        case .opening: cancelAudio(keepForReview: false); resumeCountdown()
        case .thinking: cancelAudio(keepForReview: true); resumeCountdown()
        case .ready, .failed: startRecording(answer: answer, held: false)
        }
    }

    func holdMic(answer: Bool = false) {
        guard mic == .ready || mic == .failed else { return }
        startRecording(answer: answer, held: true)
    }

    func releaseMic() {
        guard startedWithHold else { return }
        if mic == .opening {
            cancelAudio(keepForReview: false)
            resumeCountdown()
        }
        if mic == .listening || mic == .answering { finishRecording() }
        startedWithHold = false
    }

    func askMovesByVoice() {
        open(.moves)
        readMoves()
    }

    func readMoves() {
        let left = draft.items.filter { !draft.move($0).isHandled(for: $0) }
        let names = left.map { $0.exercise.name }.joined(separator: ", ")
        let line = left.isEmpty ? "No moves left." : "\(left.count) left: \(names)."
        acceptingAnswers = true
        speakQuestion(line)
    }

    func choose(_ index: Int) {
        guard let question, question.options.indices.contains(index) else { return }
        cancelAudio(keepForReview: false)
        clearQuestion()
        switch question.options[index].1 {
        case .commands(let commands):
            execute(WorkoutInterpretation(commands), capture: question.capture, confirmed: true)
        case let .edit(id, index, audioID):
            guard let item = draft.items.first(where: { $0.id == id }) else { return }
            showManual(item: item, index: index, audioID: audioID)
        case .dismiss:
            if var capture = question.capture {
                capture.disposition = .canceled
                _ = app.recordWorkoutEvent(.capture(capture, receipt: nil))
            }
            resumeCountdown()
        }
    }

    private func startRecording(answer: Bool, held: Bool) {
        guard canInteract, draft.phase != .paused, !(sheet == .safety && draft.safety?.redFlag == true) else { return }
        let answer = answer || question != nil
        audio.stopOutput()
        isPlaying = false
        freezeCountdown()
        if showTip {
            UserDefaults.standard.set(true, forKey: "did-see-workout-mic-tip")
            showTip = false
        }
        startedWithHold = held
        mic = .opening
        generation = UUID()
        let token = generation
        operation = Task { [weak self] in
            guard let self else { return }
            guard await WorkoutVoiceIO.requestMicrophone() else {
                if generation == token { showFailure("Microphone access is off", recording: nil) }
                return
            }
            guard generation == token, !Task.isCancelled else { return }
            audio.cue(.listening)
            try? await Task.sleep(for: .milliseconds(160))
            guard generation == token, !Task.isCancelled else { return }
            if UIAccessibility.isVoiceOverRunning {
                audio.speak(answer ? "Answer" : "Listening") { [weak self] in
                    self?.openInput(answer: answer, held: held, token: token)
                }
            } else {
                openInput(answer: answer, held: held, token: token)
            }
        }
    }

    private func openInput(answer: Bool, held: Bool, token: UUID) {
        guard generation == token else { return }
        let id = UUID()
        let recording = WorkoutCapture(id: id, itemID: focusID ?? draft.currentID, startedAt: .now)
        guard let url = app.workoutAudioURL(id), app.recordWorkoutEvent(.capture(recording, receipt: nil)) else {
            mic = .failed
            return
        }
        capture = recording
        do {
            let started = ContinuousClock.now
            try audio.record(to: url)
            mic = answer ? .answering : .listening
            if answer { answerDeadline = Date.now.addingTimeInterval(6) }
            meterInput(answer: answer, held: held, started: started)
        } catch {
            showFailure("Couldn’t open the microphone", recording: recording)
        }
    }

    private func meterInput(answer: Bool, held: Bool, started: ContinuousClock.Instant) {
        meter?.cancel()
        meter = Task { [weak self] in
            var shownActivity: ContinuousClock.Instant?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(55))
                guard !Task.isCancelled, let self else { return }
                let activity = audio.inputActivity()
                level = min(1, max(0, Double(activity.level + 56) / 44))
                let now = ContinuousClock.now
                if answer, let lastAudibleAt = activity.lastAudibleAt, lastAudibleAt != shownActivity {
                    shownActivity = lastAudibleAt
                    let remaining = max(.zero, WorkoutSpeechWindow.quietTime - (now - lastAudibleAt))
                    let components = remaining.components
                    answerDeadline = Date.now.addingTimeInterval(
                        Double(components.seconds) + Double(components.attoseconds) / 1e18
                    )
                }
                if let end = activity.end(at: now, started: started, answer: answer, held: held) {
                    if end == .noAnswer { finishAnswerWindow() }
                    else { finishRecording() }
                    return
                }
            }
        }
    }

    private func finishAnswerWindow() {
        let silent = capture
        cancelAudio(keepForReview: false)
        if var silent {
            silent.disposition = .canceled
            _ = app.recordWorkoutEvent(.capture(silent, receipt: nil))
        }
        resumeCountdown()
    }

    private func finishRecording() {
        meter?.cancel()
        meter = nil
        level = 0
        answerDeadline = nil
        audio.stopRecording()
        guard var recorded = capture, let url = app.workoutAudioURL(recorded.id) else {
            mic = .ready
            return
        }
        let answering = mic == .answering
        mic = .thinking
        thinkingSince = .now
        let token = generation
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let transcript = try await transcriber.transcribeWorkout(url: url)
                guard generation == token, !Task.isCancelled else { return }
                let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw VoiceTranscriptionError.emptyTranscript }
                recorded.transcript = text
                capture = recorded
                guard app.recordWorkoutEvent(.capture(recorded, receipt: nil)) else { return }
                if sheet == .safety {
                    await handleSafetyAnswer(text, recording: recorded, token: token)
                    return
                }
                if answering || question != nil || sheet == .moves {
                    guard handleAnswer(text, recording: recorded) else {
                        recorded.disposition = .canceled
                        _ = app.recordWorkoutEvent(.capture(recorded, receipt: nil))
                        resetMic()
                        resumeCountdown()
                        return
                    }
                    return
                }
                let resolution = await WorkoutInterpreter.resolve(text, in: draft, focusedItemID: focusID,
                                                                  hosted: offline ? nil : app.hostedWorkoutInterpreter)
                guard generation == token, !Task.isCancelled else { return }
                let result: WorkoutInterpretation
                switch resolution {
                case .resolved(let interpretation):
                    result = interpretation
                case .retained(let symptom):
                    if let symptom {
                        resetMic()
                        applySafetyAndRetainRest(symptom, recording: recorded)
                    } else {
                        keepForReview(recorded)
                    }
                    return
                }
                recorded.interpretation = result
                capture = recorded
                if let clarification = result.clarification, clarification.options.count == 2 {
                    if let safety = WorkoutInterpreter.symptom(in: text), safety.redFlag == true {
                        resetMic()
                        applySafetyAndRetainRest(safety, recording: recorded)
                        return
                    }
                    recorded.disposition = .kept
                    _ = app.recordWorkoutEvent(.capture(recorded, receipt: nil))
                    resetMic()
                    showQuestion(WorkoutQuestion(text: clarification.question,
                                                options: clarification.options.map { ($0.label, .commands($0.commands)) },
                                                capture: recorded))
                    return
                }
                let panel = previewFor(result, transcript: text)
                if !panel.chips.isEmpty || !panel.notes.isEmpty {
                    preview = panel
                    try await Task.sleep(for: .milliseconds(400))
                }
                guard generation == token, !Task.isCancelled else { return }
                resetMic()
                applyInterpretation(result, recording: recorded)
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                if answering {
                    recorded.disposition = .failed
                    _ = app.recordWorkoutEvent(.capture(recorded, receipt: nil))
                    resetMic()
                } else {
                    showFailure("Didn’t catch that · try again or type", recording: recorded)
                }
            }
        }
    }

    private func handleSafetyAnswer(_ text: String, recording: WorkoutCapture, token: UUID) async {
        guard let safety = draft.safety, !safety.redFlag else { return }
        let answer = await WorkoutSafetyAnswer.resolve(text, hosted: offline ? nil : app.hostedSafetyAnswer)
        guard generation == token, !Task.isCancelled, sheet == .safety,
              draft.safety == safety, canInteract else { return }

        var recorded = recording
        recorded.disposition = answer == .unclear ? .canceled : .applied
        guard app.recordWorkoutEvent(.capture(recorded, receipt: nil)) else {
            resetMic()
            return
        }
        resetMic()
        switch answer {
        case .continueWorkout: continueAfterSymptom()
        case .endWorkout: review()
        case .unclear: break
        }
    }

    private func handleAnswer(_ text: String, recording: WorkoutCapture) -> Bool {
        let input = WorkoutInterpreter.normalized(text)
        var recording = recording
        recording.disposition = .applied
        if let question {
            let matched = WorkoutInterpreter.matchingItems(in: text, items: draft.items)
            guard let index = question.options.firstIndex(where: { option in
                let label = WorkoutInterpreter.normalized(option.0)
                if input == label || input.hasSuffix(" " + label) { return true }
                if case .commands(let commands) = option.1, matched.count == 1 {
                    return commands.contains { $0.itemID == matched[0].id }
                }
                return false
            }) else { return false }
            _ = app.recordWorkoutEvent(.capture(recording, receipt: nil))
            resetMic()
            choose(index)
            return true
        }
        if sheet == .moves {
            let candidates = WorkoutInterpreter.matchingItems(in: text, items: draft.items)
            if candidates.count == 1, let target = candidates.first {
                recording.itemID = target.id
                _ = app.recordWorkoutEvent(.capture(recording, receipt: nil))
                resetMic()
                navigate(target)
                return true
            }
            if let result = WorkoutInterpreter.local(text, in: draft), let clarification = result.clarification,
               clarification.options.count == 2 {
                recording.disposition = .kept
                _ = app.recordWorkoutEvent(.capture(recording, receipt: nil))
                resetMic()
                sheet = nil
                showQuestion(WorkoutQuestion(text: clarification.question,
                                             options: clarification.options.map { ($0.label, .commands($0.commands)) },
                                             capture: recording))
                return true
            }
        }
        return false
    }

    private func clearQuestion() {
        question = nil
        acceptingAnswers = false
    }

    private func showQuestion(_ question: WorkoutQuestion) {
        self.question = question
        acceptingAnswers = true
        speakQuestion(question.text)
    }

    private func speakQuestion(_ text: String) {
        audio.cue(.question)
        audio.speak(text) { [weak self] in
            guard let self, acceptingAnswers, mic == .ready else { return }
            acceptingAnswers = false
            startRecording(answer: true, held: false)
        }
    }

    private func showFailure(_ message: String, recording: WorkoutCapture?) {
        resetMic()
        mic = .failed
        audio.cue(.error)
        if var recording {
            recording.disposition = .failed
            let receipt = WorkoutReceipt(title: message, itemID: recording.itemID, kind: .failure, audioID: recording.id)
            _ = app.recordWorkoutEvent(.capture(recording, receipt: receipt))
        } else {
            app.workoutError = message
        }
        resumeCountdown()
    }

    private func keepForReview(_ recording: WorkoutCapture) {
        var recording = recording
        recording.disposition = .kept
        let receipt = WorkoutReceipt(title: "Kept for review", spoken: "Saved for review.", itemID: recording.itemID, kind: .kept, audioID: recording.id)
        _ = app.recordWorkoutEvent(.capture(recording, receipt: receipt))
        resetMic()
        audio.speak("Saved for review.")
        resumeCountdown()
    }

    private func resetMic() {
        capture = nil
        mic = .ready
        thinkingSince = nil
        preview = nil
        answerDeadline = nil
    }

    private func cancelAudio(keepForReview: Bool) {
        generation = UUID()
        operation?.cancel()
        operation = nil
        meter?.cancel()
        meter = nil
        audio.stopRecording()
        audio.stopOutput()
        isPlaying = false
        acceptingAnswers = false
        if var capture {
            capture.disposition = keepForReview ? .kept : .canceled
            _ = app.recordWorkoutEvent(.capture(capture, receipt: nil))
        }
        resetMic()
    }

    private func freezeCountdown() {
        guard let deadline = countdownDeadline else { return }
        pausedCountdown = max(0, deadline.timeIntervalSinceNow)
        autoAdvance?.cancel()
        autoAdvance = nil
        countdownDeadline = nil
    }

    private func cancelCountdown() {
        autoAdvance?.cancel()
        autoAdvance = nil
        countdownDeadline = nil
        pausedCountdown = nil
        countdownDestination = nil
    }

    private func resumeCountdown() {
        guard let remaining = pausedCountdown, let countdownDestination, draft.phase == .active, sheet == nil,
              question == nil, draft.safety == nil, !isScrolling, !isPlaying,
              mic == .ready || mic == .failed else { return }
        pausedCountdown = nil
        scheduleCountdown(remaining, destination: countdownDestination)
    }

    private func startCountdown(for item: RoutineItem) {
        guard draft.phase == .active, draft.safety == nil else { return }
        let destination: WorkoutCountdownDestination
        if let next = draft.nextPending(after: item.id) {
            destination = .move(next)
        } else if draft.handledCount == draft.items.count {
            destination = .review
        } else {
            return
        }
        cancelCountdown()
        countdownDestination = destination
        pausedCountdown = Self.reviewSeconds
        resumeCountdown()
    }

    func scrollInteractionChanged(_ isActive: Bool) {
        isScrolling = isActive
        if isActive { freezeCountdown() }
        else { resumeCountdown() }
    }

    private func scheduleCountdown(_ seconds: TimeInterval, destination: WorkoutCountdownDestination) {
        countdownDeadline = Date.now.addingTimeInterval(seconds)
        autoAdvance = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, canInteract, draft.phase == .active else { return }
            switch destination {
            case .move(let item): navigate(item)
            case .review:
                if draft.handledCount == draft.items.count { review() }
                else { cancelCountdown() }
            }
        }
    }
}

private extension WorkoutController {
    func target(for command: WorkoutCommand) -> RoutineItem? {
        if let id = command.itemID { return draft.items.first { $0.id == id } }
        if command.intent == .amend, let id = draft.lastAction?.itemID {
            return draft.items.first { $0.id == id }
        }
        return draft.items.first { $0.id == focusID } ?? draft.current
    }

    func indexes(for command: WorkoutCommand, move: WorkoutMove, item: RoutineItem) -> [Int] {
        if command.intent == .amend {
            if let requested = command.sets?.compactMap(\.index), !requested.isEmpty {
                return requested.filter { index in move.sets[index]?.skipped == false }
            }
            if command.operation == .last {
                if command.itemID == nil, draft.lastAction?.itemID == item.id,
                   let last = draft.lastAction?.indexes.last, move.sets[last]?.skipped == false {
                    return [last]
                }
                return move.doneSets.last.map { [$0.index] } ?? []
            }
            if command.itemID == nil, let last = draft.lastAction, last.itemID == item.id {
                return last.indexes.filter { move.sets[$0]?.skipped == false }
            }
            return move.doneSets.last.map { [$0.index] } ?? []
        }
        let count = min(max(1, command.count ?? 1), 100)
        let next = move.nextSet(for: item)
        let additional = max(item.workoutSetCount, move.sets.keys.max() ?? 0) + 1
        let scheduled = next <= item.workoutSetCount
            ? (next...item.workoutSetCount).filter { move.sets[$0] == nil }
            : []
        let needed = max(0, count - scheduled.count)
        return Array((scheduled + Array(additional..<(additional + needed))).prefix(count)).filter { $0 <= Int(Int16.max) }
    }

    func projectedValues(for command: WorkoutCommand, item: RoutineItem, move: WorkoutMove, indexes: [Int]) -> [WorkoutValues] {
        var projected: [WorkoutValues] = []
        let latestInWorkout = draft.moves.values.flatMap(\.doneSets).max { $0.performedAt < $1.performedAt }
        var recent = move.doneSets.last?.values ?? latestInWorkout?.values
        for (offset, index) in indexes.enumerated() {
            var values = command.intent == .amend ? move.sets[index]?.values ?? WorkoutValues() : WorkoutValues()
            let defaults = command.defaults ?? WorkoutValues()
            if command.carryBand == true {
                values.bandResistance = recent?.bandResistance
            }
            if command.carryWeight == true {
                values.weightValue = recent?.weightValue
                values.weightUnit = recent?.weightUnit
            }
            values = values.applying(defaults)
            if command.intent == .logSets {
                for exception in command.sets ?? [] where exception.index == offset + 1 || (exception.index == -1 && offset == indexes.count - 1) {
                    values = values.applying(exception.values)
                }
                if defaults.quantity == nil, command.count != nil || command.operation == .confirmedTimedSet {
                    let prescribed = item.manualWorkoutValues
                    if values.quantity == nil {
                        values.reps = prescribed.reps
                        values.durationSeconds = prescribed.durationSeconds
                    }
                    if values.resistance == nil, command.carryBand != true, command.carryWeight != true {
                        values.bandResistance = prescribed.bandResistance
                        values.weightValue = prescribed.weightValue
                        values.weightUnit = prescribed.weightUnit
                    }
                }
            } else if command.intent == .amend {
                for change in command.sets ?? [] where change.index == index {
                    values = values.applying(change.values)
                }
            }
            projected.append(values)
            recent = values
        }
        return projected
    }

    func previewFor(_ interpretation: WorkoutInterpretation, transcript: String) -> WorkoutPreview {
        var result = WorkoutPreview()
        for command in interpretation.commands where command.intent == .logSets || command.intent == .amend {
            guard let item = target(for: command) else { continue }
            let move = draft.move(item)
            let indexes = indexes(for: command, move: move, item: item)
            let values = projectedValues(for: command, item: item, move: move, indexes: indexes)
            for (index, value) in zip(indexes, values) {
                if indexes.count == 1 {
                    result.chips.append("Set \(index)")
                    if let quantity = value.quantityText { result.chips.append(quantity) }
                    if let resistance = value.resistance { result.chips.append(resistance) }
                    if let pain = value.pain { result.chips.append("Pain \(pain)") }
                } else {
                    let details = [value.quantityText, value.resistance, value.pain.map { "Pain \($0)" }].compactMap { $0 }
                    result.chips.append((["Set \(index)"] + details).joined(separator: " · "))
                }
                if let note = value.note, !result.notes.contains(note) { result.notes.append(note) }
            }
        }
        if let symptom = WorkoutInterpreter.symptom(in: transcript)?.symptom, !result.notes.contains(symptom) {
            result.notes.append(symptom)
        }
        return result
    }

    func execute(_ interpretation: WorkoutInterpretation, capture: WorkoutCapture?, confirmed: Bool = false) {
        guard canInteract else { return }
        var recorded = capture
        recorded?.disposition = .applied
        let originalClarification = recorded?.interpretation?.clarification
        recorded?.interpretation = WorkoutInterpretation(interpretation.commands, clarification: originalClarification)
        var commands = interpretation.commands
        let text = recorded?.transcript
        // Check the original wording even if the hosted result omitted or rewrote a symptom.
        if let text, var evidence = WorkoutInterpreter.symptom(in: text) {
            let modelTarget = commands.first(where: { $0.intent == .symptom })?.itemID
            evidence.itemID = modelTarget ?? commands.first(where: { [.logSets, .amend, .skip].contains($0.intent) })?.itemID
            commands.removeAll { $0.intent == .symptom }
            commands.append(evidence)
        } else if let text {
            commands = commands.filter { command in
                guard command.intent == .symptom, let symptom = command.symptom else { return command.intent != .symptom }
                if let rating = WorkoutInterpreter.numericPain(in: symptom), rating < 5 { return false }
                return !symptom.isEmpty && text.range(of: symptom, options: .caseInsensitive) != nil
            }.map { command in
                guard command.intent == .symptom, let symptom = command.symptom,
                      let range = text.range(of: symptom, options: .caseInsensitive) else { return command }
                var command = command
                command.symptom = String(text[range])
                // Emergency escalation uses the local keyword rules applied to the patient's wording.
                command.redFlag = false
                return command
            }
        }
        guard !commands.isEmpty else {
            if let recorded { keepForReview(recorded) }
            return
        }

        let actionCommands = commands.filter { [.logSets, .amend, .skip, .symptom].contains($0.intent) }
        if !actionCommands.isEmpty {
            applyCommands(actionCommands, recorded: recorded, confirmed: confirmed)
            return
        }
        guard commands.count == 1, let command = commands.first else {
            if let recorded { keepForReview(recorded) }
            return
        }
        if command.intent == .undo {
            undo(recording: recorded)
            return
        }
        if command.intent == .unclear {
            if let recorded { keepForReview(recorded) }
            return
        }
        if command.intent == .control, command.operation == .cancel {
            if let recorded { _ = app.recordWorkoutEvent(.capture(recorded, receipt: nil)) }
            askDiscard()
            return
        }
        if let recorded { _ = app.recordWorkoutEvent(.capture(recorded, receipt: nil)) }
        switch command.intent {
        case .navigate:
            switch command.operation {
            case .next: moveRelative(1)
            case .previous: moveRelative(-1)
            default:
                if let target = target(for: command) { navigate(target) }
            }
        case .query:
            switch command.operation {
            case .left: askMovesByVoice()
            case .next:
                if let next = draft.nextPending(after: draft.currentID) { audio.speak("Next: \(next.exercise.name).") }
                else { audio.speak("No moves left.") }
                resumeCountdown()
            default:
                audio.speak("\(draft.current.exercise.name), set \(currentMove.nextSet(for: draft.current)).")
                resumeCountdown()
            }
        case .control:
            switch command.operation {
            case .pause: pause()
            case .finish: review()
            case .resume: audio.speak("Tap Resume to keep going.")
            case .start: audio.speak("Your workout is in progress.")
            default: break
            }
            resumeCountdown()
        default: break
        }
    }

    func applyCommands(_ commands: [WorkoutCommand], recorded: WorkoutCapture?, confirmed: Bool) {
        var changes: [UUID: WorkoutMove] = [:]
        var receipt: WorkoutReceipt?
        var safety: WorkoutSafety?
        var recorded = recorded
        let date = recorded?.startedAt ?? Date.now
        let movementCommands = commands.filter { $0.intent != .symptom }
        let distinctMoves = Set(movementCommands.compactMap { target(for: $0)?.id })
        if distinctMoves.count > 1, !confirmed {
            offerConfirmation("Apply changes to \(distinctMoves.count) moves?", commands: commands, recording: recorded)
            return
        }

        for command in commands {
            guard let item = target(for: command) else {
                if let recorded { keepForReview(recorded) }
                return
            }
            var move = changes[item.id] ?? draft.move(item)
            var edits: [WorkoutSet] = []
            if command.intent == .logSets || command.intent == .amend {
                let indexes = indexes(for: command, move: move, item: item)
                guard !indexes.isEmpty else {
                    if let recorded {
                        let detail = command.intent == .amend ? "No matching set to change" : "No set available to log"
                        showFailure(detail, recording: recorded)
                    }
                    return
                }
                let projected = projectedValues(for: command, item: item, move: move, indexes: indexes)
                if projected.contains(where: { !valid($0) }) || (command.count ?? 1) < 1 || (command.count ?? 1) > 100 {
                    if let safety = commands.first(where: { $0.intent == .symptom }), safety.redFlag == true, let recorded {
                        applySafetyAndRetainRest(safety, recording: recorded)
                    } else if let recorded {
                        offerEdit(item: item, index: indexes[0], recording: recorded)
                    }
                    return
                }
                if !confirmed, let unlikely = projected.first(where: { implausible($0, for: item) }) {
                    if let safety = commands.first(where: { $0.intent == .symptom }), safety.redFlag == true, let recorded {
                        applySafetyAndRetainRest(safety, recording: recorded)
                        return
                    }
                    let value = unlikely.quantityText ?? unlikely.resistance ?? "these values"
                    offerConfirmation("Log \(value) for \(item.exercise.name)?", commands: commands, recording: recorded,
                                      alternative: .edit(item.id, indexes[0], recorded?.id))
                    return
                }
                for (index, values) in zip(indexes, projected) {
                    var set = move.sets[index] ?? WorkoutSet(index: index, performedAt: date)
                    if let old = set.values.quantity, old != values.quantity { set.previousQuantity = old }
                    set.values = values
                    set.source = recorded == nil ? .typed : .voice
                    set.audioID = recorded?.id ?? set.audioID
                    set.skipped = false
                    move.sets[index] = set
                    edits.append(set)
                }
                if let rating = edits.compactMap({ $0.values.pain }).max(), rating >= 5,
                   !commands.contains(where: { $0.intent == .symptom }) {
                    let message = "Pain \(rating)/10"
                    move.symptoms.append(message)
                    safety = WorkoutSafety(itemID: item.id, text: message, redFlag: false)
                }
                receipt = makeReceipt(item: item, sets: edits, correction: command.intent == .amend)
            } else if command.intent == .skip {
                for index in 1...item.workoutSetCount where move.sets[index] == nil {
                    var set = WorkoutSet(index: index, performedAt: date)
                    set.skipped = true
                    set.source = recorded == nil ? .typed : .voice
                    set.audioID = recorded?.id
                    move.sets[index] = set
                    edits.append(set)
                }
                guard !edits.isEmpty else { continue }
                let whole = move.doneSets.isEmpty
                let title = whole ? "Skipped \(item.exercise.name) · today only" : "Skipped \(edits.count) remaining \(edits.count == 1 ? "set" : "sets") · \(item.exercise.name)"
                if let old = receipt, old.itemID == item.id {
                    receipt = WorkoutReceipt(title: "\(old.title) · \(edits.count) skipped", spoken: "Set logged. Rest skipped.",
                                             notes: old.notes, itemID: item.id, indexes: old.indexes + edits.map(\.index))
                } else {
                    receipt = WorkoutReceipt(title: title, spoken: whole ? "Move skipped." : "Remaining sets skipped.",
                                             itemID: item.id, indexes: edits.map(\.index))
                }
            } else if let symptom = command.symptom, !symptom.isEmpty {
                move.symptoms.append(symptom)
                safety = WorkoutSafety(itemID: item.id, text: symptom, redFlag: command.redFlag == true)
                if receipt == nil {
                    receipt = WorkoutReceipt(title: "Symptom noted · \(item.exercise.name)", notes: [symptom], itemID: item.id)
                }
            }
            move.touchedAt = move.touchedAt ?? date
            changes[item.id] = move
        }
        guard let receipt, !changes.isEmpty else {
            if let recorded { _ = app.recordWorkoutEvent(.capture(recorded, receipt: nil)) }
            resumeCountdown()
            return
        }
        if let id = receipt.itemID { recorded?.itemID = id }
        let action = WorkoutAction(moves: draft.items.compactMap { changes[$0.id] }, receipt: receipt, safety: safety)
        if app.recordWorkoutEvent(.action(action, recorded)) {
            let corrected = commands.contains { $0.intent == .amend }
            // An explicit named report selects the move just logged. A named correction or skip
            // keeps the patient where they were when they spoke.
            if draft.phase == .active, commands.contains(where: { $0.intent == .logSets }), let id = receipt.itemID, id != draft.currentID {
                _ = app.recordWorkoutEvent(.navigate(id))
                cancelCountdown()
            }
            let committedSet = commands.contains { $0.intent == .logSets || $0.intent == .skip }
            afterCommit(action, allowAdvance: committedSet && (!corrected || draft.handledCount == draft.items.count))
        }
    }

    func applySafetyAndRetainRest(_ safety: WorkoutCommand, recording: WorkoutCapture) {
        var recording = recording
        recording.disposition = .kept
        applyCommands([safety], recorded: recording, confirmed: true)
    }

    func offerEdit(item: RoutineItem, index: Int, recording: WorkoutCapture) {
        var recording = recording
        recording.disposition = .kept
        let receipt = WorkoutReceipt(title: "Check the set details", itemID: item.id, indexes: [index],
                                     kind: .kept, audioID: recording.id)
        _ = app.recordWorkoutEvent(.capture(recording, receipt: receipt))
        showManual(item: item, index: index, audioID: recording.id)
    }

    func offerConfirmation(_ text: String, commands: [WorkoutCommand], recording: WorkoutCapture?, alternative: WorkoutQuestion.Choice = .dismiss) {
        var recording = recording
        if var pending = recording {
            pending.disposition = .kept
            _ = app.recordWorkoutEvent(.capture(pending, receipt: nil))
            recording = pending
        }
        let alternativeLabel = if case .edit = alternative { "Edit set" } else { "Keep current" }
        showQuestion(WorkoutQuestion(text: text, options: [("Use as stated", .commands(commands)), (alternativeLabel, alternative)],
                                     capture: recording))
    }

    func valid(_ values: WorkoutValues) -> Bool {
        if let reps = values.reps, !(1...Int(Int32.max)).contains(reps) { return false }
        if let seconds = values.durationSeconds, !(1...Int(Int32.max)).contains(seconds) { return false }
        if let pain = values.pain, !(0...10).contains(pain) { return false }
        if let weight = values.weightValue, !weight.isFinite || weight < 0 || weight > 999_999.99 || values.weightUnit == nil { return false }
        return true
    }

    func implausible(_ values: WorkoutValues, for item: RoutineItem) -> Bool {
        if item.workoutMode == .duration, values.reps != nil { return true }
        if item.workoutMode == .reps, values.durationSeconds != nil { return true }
        if item.targetBandResistance != nil, item.targetWeightValue == nil, values.weightValue != nil { return true }
        if let value = values.quantity, let target = item.workoutTarget, value >= 20, Double(value) > Double(target) * 3 {
            return true
        }
        return false
    }

    func makeReceipt(item: RoutineItem, sets: [WorkoutSet], correction: Bool) -> WorkoutReceipt {
        let itemName = draft.currentID == item.id ? "" : " · \(item.exercise.name)"
        let notes = sets.compactMap { $0.values.note }
        let title: String
        let spoken: String
        if let set = sets.first, sets.count == 1 {
            if correction, let before = set.previousQuantity, let after = set.values.quantity, before != after {
                title = "Set \(set.index) changed \(before) → \(after)\(itemName)"
                spoken = "Set \(set.index): \(after)."
            } else {
                let details = [set.values.quantityText, set.values.resistance, set.values.pain.map { "Pain \($0)" }].compactMap { $0 }
                title = "Set \(set.index) \(correction ? "updated" : "logged")" + (details.isEmpty ? "" : " · " + details.joined(separator: " · ")) + itemName
                let line = [set.values.quantity.map(String.init), set.values.resistance, set.values.pain.map { "pain \($0)" }].compactMap { $0 }
                spoken = line.isEmpty ? "Set \(set.index) logged." : "Set \(set.index): \(line.joined(separator: ", "))."
            }
        } else if sets.isEmpty {
            title = "Updated \(item.exercise.name)"
            spoken = "Updated."
        } else {
            let values = sets.compactMap { $0.values.quantity.map(String.init) }.joined(separator: ", ")
            let unit = item.workoutMode == .duration ? " sec" : " reps"
            let all = !correction && sets.count == item.workoutSetCount && sets.first?.index == 1
            let summary = all ? "All \(sets.count) sets" : "\(sets.count) sets \(correction ? "updated" : "logged")"
            let resistances = Set(sets.compactMap(\.values.resistance))
            let resistance = resistances.count == 1 && sets.allSatisfy { $0.values.resistance != nil }
                ? resistances.first.map { " · " + $0 } ?? "" : ""
            title = summary + (values.isEmpty ? "" : " · " + values + unit) + resistance + itemName
            spoken = "\(sets.count) sets \(correction ? "updated" : "logged")."
        }
        return WorkoutReceipt(title: title, spoken: spoken, notes: notes, itemID: item.id, indexes: sets.map(\.index))
    }

    func afterCommit(_ action: WorkoutAction, allowAdvance: Bool) {
        audio.cue(.success)
        if let safety = action.safety {
            cancelCountdown()
            lastSheet = .safety
            sheet = .safety
            if safety.redFlag {
                audio.speak("Stop exercising.")
            } else {
                acceptingAnswers = true
                speakQuestion("Symptom noted. Keep going?")
            }
            return
        }
        if let spoken = action.receipt.spoken { audio.speak(spoken) }
        let item = draft.current
        if allowAdvance && (draft.handledCount == draft.items.count ||
            (action.receipt.itemID == item.id && draft.move(item).isHandled(for: item))) {
            startCountdown(for: item)
        } else {
            resumeCountdown()
        }
    }
}
