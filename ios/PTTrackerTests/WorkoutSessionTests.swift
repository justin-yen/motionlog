import XCTest
@testable import PTTracker

final class WorkoutSessionTests: XCTestCase {
    @MainActor
    func testStoryboardCommandsKeepPerSetValuesAndUndoAsOneAction() async throws {
        let (app, controller, _) = try await session()
        let rotation = controller.draft.items[0]
        let first = try interpret("I did ten reps with the red band. Pain was two. Felt it more on the left side.", with: controller)
        apply(first, with: controller)
        XCTAssertEqual(app.workoutDraft?.move(rotation).sets[1]?.values,
                       WorkoutValues(reps: 10, bandResistance: "Red band", pain: 2, note: "Felt it more on the left side."))

        apply(try interpret("Did two more, ten each, same band.", with: controller), with: controller)
        XCTAssertEqual(controller.draft.move(rotation).orderedSets.compactMap(\.values.bandResistance), ["Red band", "Red band", "Red band"])
        XCTAssertNotNil(controller.countdownDeadline)
        controller.undo()
        XCTAssertEqual(controller.draft.setCount, 1)
        apply(try interpret("Did two more, ten each, same band.", with: controller), with: controller)
        apply(try interpret("Actually, the last one was eight.", with: controller), with: controller)
        XCTAssertNotNil(controller.countdownDeadline)
        XCTAssertEqual(controller.draft.move(rotation).sets[3]?.values.reps, 8)
        XCTAssertEqual(controller.draft.move(rotation).sets[3]?.previousQuantity, 10)

        let ambiguous = try interpret("Next, the wall slide.", with: controller)
        XCTAssertEqual(ambiguous.clarification?.question, "Which wall slide?")
        XCTAssertEqual(ambiguous.clarification?.options.map(\.label), ["Facing wall", "Facing forward"])
        let wall = try XCTUnwrap(ambiguous.clarification?.options.first)
        apply(WorkoutInterpretation(wall.commands), with: controller)

        let plank = controller.draft.items[3]
        apply(try interpret("Three sets of side plank, thirty seconds each. The second was only twenty-five and the third only fifteen.", with: controller),
              with: controller)
        XCTAssertEqual(controller.draft.move(plank).orderedSets.compactMap(\.values.durationSeconds), [30, 25, 15])
        XCTAssertEqual(controller.draft.move(plank).orderedSets.map { $0.isShort(for: plank) }, [false, true, true])
        controller.undo()
        XCTAssertTrue(controller.draft.move(plank).sets.isEmpty)
        XCTAssertTrue(controller.draft.move(controller.draft.items[1]).sets.isEmpty)

        apply(try interpret("Change set one of band rotations to nine.", with: controller), with: controller)
        XCTAssertEqual(controller.draft.move(rotation).sets[1]?.values.reps, 9)
        XCTAssertEqual(controller.draft.move(rotation).sets[1]?.previousQuantity, 10)
    }

    @MainActor
    func testCountOnlyFillsPrescriptionForEachSetAndExplicitValuesWin() async throws {
        let (_, controller, _) = try await session()
        let items = controller.draft.items
        let (band, reps, timed, weighted) = (items[0], items[1], items[3], items[4])
        for (item, phrase, expected) in [
            (timed, "I did three sets.", WorkoutValues(durationSeconds: 30)),
            (reps, "Three sets.", WorkoutValues(reps: 10)),
            (band, "Completed three sets.", WorkoutValues(reps: 10, bandResistance: "Red band")),
            (weighted, "I did three sets.", WorkoutValues(reps: 12, weightValue: 10, weightUnit: .lb)),
        ] {
            controller.navigate(item)
            apply(try interpret(phrase, with: controller), with: controller)
            XCTAssertEqual(controller.currentMove.doneSets.map(\.values), Array(repeating: expected, count: 3))
        }

        apply(try interpret("I did two more sets at fifteen pounds.", with: controller), with: controller)
        XCTAssertEqual(controller.currentMove.doneSets.suffix(2).map(\.values),
                       Array(repeating: WorkoutValues(reps: 12, weightValue: 15, weightUnit: .lb), count: 2))
        controller.navigate(timed)
        apply(try interpret("I did three sets. The second was only twenty seconds.", with: controller), with: controller)
        XCTAssertEqual(controller.currentMove.doneSets.suffix(3).compactMap(\.values.durationSeconds), [30, 20, 30])
        controller.navigate(reps)
        apply(try interpret("I did three sets of eight.", with: controller), with: controller)
        XCTAssertEqual(controller.currentMove.doneSets.suffix(3).compactMap(\.values.reps), [8, 8, 8])
        XCTAssertNil(WorkoutInterpreter.local("I need to do three sets.", in: controller.draft))
        XCTAssertNil(WorkoutInterpreter.local("There are three sets.", in: controller.draft))
    }

    @MainActor
    func testReviewCountdownPausesDuringScrollAndEditing() async throws {
        let (_, controller, _) = try await session()
        apply(try interpret("I did three sets.", with: controller), with: controller)
        XCTAssertGreaterThan(try XCTUnwrap(controller.countdownDeadline).timeIntervalSinceNow, 9.8)

        controller.scrollInteractionChanged(true)
        let remaining = try XCTUnwrap(controller.pausedCountdown)
        XCTAssertNil(controller.countdownDeadline)
        controller.showManual(index: 1)
        controller.scrollInteractionChanged(false)
        XCTAssertNil(controller.countdownDeadline)
        XCTAssertEqual(controller.pausedCountdown, remaining)
        let item = controller.draft.current
        controller.saveManual(item: item, index: 1, values: WorkoutValues(reps: 8), audioID: nil)
        XCTAssertEqual(controller.draft.currentID, item.id)
        XCTAssertEqual(controller.pausedCountdown, nil)
        XCTAssertEqual(try XCTUnwrap(controller.countdownDeadline).timeIntervalSinceNow, remaining, accuracy: 0.2)
        controller.pause()
        XCTAssertNil(controller.countdownDeadline)
        XCTAssertNotNil(controller.pausedCountdown)
        controller.resume()
        XCTAssertNotNil(controller.countdownDeadline)
    }

    @MainActor
    func testLastMoveStartsEndCountdownAndSavingUpdatesHistory() async throws {
        let app = AppModel(repository: MockPTRepository())
        await app.loadHome()
        let date = Date.now
        let plan = try XCTUnwrap(app.plan(for: date))
        let before = try XCTUnwrap(app.historyMonth(containing: date))
        XCTAssertEqual(HistoryDaySnapshot.make(date: date, routine: plan, logs: before.logs(on: date)).status, .skipped)
        XCTAssertTrue(app.beginWorkout())
        let controller = WorkoutController(app: app, draft: try XCTUnwrap(app.workoutDraft))
        for (item, phrase) in zip(controller.draft.items, [
            "Forty-five seconds.", "Three sets with the red band.",
            "Two sets of twelve reps. The second was thirteen reps.", "Two sets with the green band.",
        ]) {
            controller.navigate(item)
            apply(try interpret(phrase, with: controller), with: controller)
        }

        XCTAssertEqual(controller.countdownDestination, .review)
        XCTAssertNotNil(controller.countdownDeadline)
        controller.showManual(index: 1)
        XCTAssertNil(controller.countdownDeadline)
        XCTAssertNotNil(controller.pausedCountdown)
        controller.sheet = nil
        controller.sheetDismissed()
        XCTAssertNotNil(controller.countdownDeadline)
        controller.stay()
        XCTAssertNil(controller.countdownDestination)
        XCTAssertEqual(controller.draft.phase, .active)

        controller.review()
        let saved = await app.saveWorkout()
        XCTAssertTrue(saved)
        let updated = try XCTUnwrap(app.historyMonth(containing: date))
        let logs = updated.logs(on: date)
        let varied = try XCTUnwrap(logs.first { $0.exerciseID == SampleData.heelRaise.id })
        XCTAssertNil(varied.repsPerSet)
        XCTAssertEqual(varied.setResults?.map(\.reps), [12, 13])
        XCTAssertEqual(HistoryDaySnapshot.make(date: date, routine: plan, logs: logs).status, .complete)
    }

    func testSpeechWindowWaitsTwoSecondsAfterQuietSpeech() {
        var window = WorkoutSpeechWindow()
        let start = ContinuousClock.now
        window.updateLevel(-24, at: start + .seconds(1))
        window.updateLevel(-48, at: start + .seconds(2.8))
        XCTAssertNil(window.end(at: start + .seconds(3), started: start, answer: false, held: false))

        window.updateLevel(-47, at: start + .seconds(4.6))
        window.updateLevel(-80, at: start + .seconds(6))
        XCTAssertNil(window.end(at: start + .seconds(6.59), started: start, answer: false, held: false))
        XCTAssertEqual(window.end(at: start + .seconds(6.6), started: start, answer: false, held: false), .process)
        XCTAssertNil(window.end(at: start + .seconds(6.6), started: start, answer: false, held: true))
        XCTAssertEqual(window.end(at: start + .seconds(60), started: start, answer: false, held: true), .process)
        XCTAssertEqual(WorkoutSpeechWindow().end(at: start + .seconds(6), started: start, answer: true, held: false), .noAnswer)
    }

    @MainActor
    func testSymptomCompositeAndHistorySave() async throws {
        let (app, controller, _) = try await session()
        let plank = controller.draft.items[3]
        let wall = controller.draft.items[2]
        apply(try interpret("Skip the forward wall slide today.", with: controller), with: controller)
        controller.navigate(plank)
        let phrase = "That’s one. Skip the rest — my shoulder feels pinchy."
        apply(try interpret(phrase, with: controller), phrase: phrase, with: controller)
        let move = controller.draft.move(plank)
        XCTAssertEqual(move.sets[1]?.values.durationSeconds, 30)
        XCTAssertEqual(move.orderedSets.map(\.skipped), [false, true, true])
        XCTAssertEqual(move.symptomText, "my shoulder feels pinchy")
        XCTAssertEqual(controller.draft.safety?.redFlag, false)
        XCTAssertNil(controller.countdownDeadline)
        XCTAssertTrue(app.history.isEmpty)
        XCTAssertEqual(controller.draft.move(wall).status(for: wall), .skipped)

        controller.review()
        let saved = await app.saveWorkout()
        XCTAssertTrue(saved)
        XCTAssertNil(app.workoutDraft)
        XCTAssertEqual(app.history.first(where: { $0.exerciseID == plank.exercise.id })?.symptomText, "my shoulder feels pinchy")
        XCTAssertEqual(app.history.first(where: { $0.exerciseID == wall.exercise.id })?.resultSummary, "Skipped")
    }

    @MainActor
    func testJournalRestoresThenAutomaticallySavesToPreviousDay() async throws {
        let (app, controller, store) = try await session()
        let oldDay = controller.draft.header.startedAt
        let item = controller.draft.current
        controller.saveManual(item: item, index: 1, values: WorkoutValues(reps: 8), audioID: nil)
        controller.pause()
        let draftID = try XCTUnwrap(app.workoutDraft?.id)
        XCTAssertEqual(try store.drafts().first?.move(item).sets[1]?.values.reps, 8)
        XCTAssertEqual(try store.drafts().first?.phase, .paused)

        let repository = MockPTRepository()
        let relaunched = AppModel(repository: repository, workoutStore: store)
        await relaunched.refreshForCurrentDayIfNeeded(at: oldDay)
        XCTAssertEqual(relaunched.workoutDraft?.id, draftID)
        let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: oldDay))
        await relaunched.refreshForCurrentDayIfNeeded(at: tomorrow)
        XCTAssertNil(relaunched.workoutDraft)
        XCTAssertTrue(try store.drafts().isEmpty)
        let logs = try await repository.logs(from: Calendar.current.startOfDay(for: oldDay), to: tomorrow)
        XCTAssertEqual(logs.map(\.sessionID), [draftID])
        XCTAssertEqual(logs.first?.status, .partial)
        XCTAssertEqual(logs.first?.repsPerSet, 8)
        XCTAssertNotNil(relaunched.workoutToast)
    }

    @MainActor
    func testExtraSetsThresholdAndRedFlags() async throws {
        let (_, controller, _) = try await session()
        let item = controller.draft.current
        apply(try interpret("Four sets of ten reps. Pain was four.", with: controller), with: controller)
        XCTAssertEqual(controller.draft.move(item).orderedSets.map(\.index), [1, 2, 3, 4])
        XCTAssertNil(controller.draft.safety)
        let threshold = "Ten reps, pain five."
        apply(try interpret(threshold, with: controller), phrase: threshold, with: controller)
        XCTAssertEqual(controller.draft.safety?.text, "pain five")
        XCTAssertEqual(controller.draft.safety?.redFlag, false)

        controller.keepPausedAfterSymptom()
        controller.resume()
        let flag = "I’m dizzy."
        apply(try interpret(flag, with: controller), phrase: flag, with: controller)
        XCTAssertEqual(controller.draft.safety?.text, "I’m dizzy")
        XCTAssertEqual(controller.draft.safety?.redFlag, true)
        XCTAssertNil(WorkoutInterpreter.symptom(in: "I’m not dizzy."))
        XCTAssertNil(WorkoutInterpreter.symptom(in: "Pain is four."))
    }

    @MainActor
    func testAmbiguityAndUnstatedPerformedValues() async throws {
        let (_, controller, _) = try await session()
        let ambiguous = try interpret("Ten, well, maybe eight.", with: controller)
        XCTAssertEqual(ambiguous.clarification?.options.map(\.label), ["10", "8"])
        XCTAssertNil(WorkoutInterpreter.local("Do not log ten reps.", in: controller.draft))

        let phrase = "I did 10 reps, pain was too, felt it more on the left side."
        apply(try interpret(phrase, with: controller), phrase: phrase, with: controller)
        let values = try XCTUnwrap(controller.currentMove.sets[1]?.values)
        XCTAssertEqual(values.reps, 10)
        XCTAssertEqual(values.pain, 2)
        XCTAssertNil(values.bandResistance)
        XCTAssertEqual(values.note, "felt it more on the left side.")
    }

    @MainActor
    func testHostedInterpreterRunsOnlyForUnresolvedWork() async throws {
        let (_, controller, _) = try await session()
        let hosted = WorkoutHostedProbe()
        let fallback: WorkoutInterpreter.HostedInterpretation = { try await hosted.interpret($0) }

        let draft = controller.draft
        _ = await WorkoutInterpreter.resolve("Ten reps, pain two.", in: draft, hosted: fallback)
        _ = await WorkoutInterpreter.resolve("My shoulder hurts.", in: draft, hosted: fallback)
        _ = await WorkoutInterpreter.resolve("Next, the wall slide.", in: draft, hosted: fallback)
        _ = await WorkoutInterpreter.resolve("The delivery is arriving on Thursday.", in: draft, hosted: fallback)
        _ = await WorkoutInterpreter.resolve("I managed a dozen reps. I feel dizzy.", in: draft, hosted: fallback)
        let initialRequests = await hosted.requests
        XCTAssertTrue(initialRequests.isEmpty)

        let phrase = "I managed a dozen reps with the red band. My shoulder hurts."
        let resolution = await WorkoutInterpreter.resolve(phrase, in: draft, hosted: fallback)
        guard case .resolved(let interpretation) = resolution else { return XCTFail("Expected a hosted result") }
        XCTAssertEqual(interpretation.commands.first?.defaults?.reps, 12)
        let requests = await hosted.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(request.transcript, phrase)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        let moves = try XCTUnwrap(body["moves"] as? [[String: Any]])
        XCTAssertEqual(Set(moves[0].keys), ["id", "name", "trackingMode", "slots"])

        apply(interpretation, phrase: phrase, with: controller)
        XCTAssertEqual(controller.draft.move(draft.current).doneSets.first?.values.reps, 12)
        XCTAssertEqual(controller.draft.safety?.text, "My shoulder hurts")
    }

    @MainActor
    func testUnavailableHostedInterpreterRetainsUnresolvedWorkAndLocalSymptom() async throws {
        let (_, controller, _) = try await session()
        let draft = controller.draft
        let noProvider: WorkoutInterpreter.HostedInterpretation = { _ in throw URLError(.timedOut) }
        let phrase = "I managed a dozen reps with the red band. My shoulder hurts."
        let offline = await WorkoutInterpreter.resolve(phrase, in: draft, hosted: nil)
        let failed = await WorkoutInterpreter.resolve(phrase, in: draft, hosted: noProvider)
        XCTAssertEqual(offline, failed)
        guard case .retained(let symptom) = failed else { return XCTFail("Expected the recording to be kept for review") }
        XCTAssertEqual(symptom?.symptom, "My shoulder hurts")
        XCTAssertEqual(symptom?.redFlag, false)
        let unclear = await WorkoutInterpreter.resolve("I managed a dozen reps.", in: draft, hosted: nil)
        XCTAssertEqual(unclear, .retained(symptom: nil))
    }

    @MainActor
    func testHostedNumericPainBelowFiveDoesNotOpenSafety() async throws {
        let (_, controller, _) = try await session()
        let interpretation = WorkoutInterpretation([
            WorkoutCommand(intent: .logSets, defaults: WorkoutValues(reps: 12, pain: 2)),
            WorkoutCommand(intent: .symptom, symptom: "Pain was a two."),
        ])
        apply(interpretation, phrase: "I managed a dozen repetitions. Pain was a two.", with: controller)
        XCTAssertEqual(controller.currentMove.sets[1]?.values.pain, 2)
        XCTAssertNil(controller.draft.safety)
        XCTAssertNil(controller.currentMove.symptomText)
    }

    func testSafetyReplyRouting() async {
        let fallback: WorkoutSafetyAnswer.Classifier = { request in
            switch request.transcript {
            case "Let’s move on to the next exercise.": return .continueWorkout
            case "I think I’m done.": return .endWorkout
            case "I’m not sure.": return .unclear
            default:
                XCTFail("Unexpected hosted reply: \(request.transcript)")
                return .unclear
            }
        }
        let cases: [(String, WorkoutSafetyAnswer)] = [
            ("Continue.", .continueWorkout), ("Keep going", .continueWorkout), ("End the workout", .endWorkout),
            ("Let’s move on to the next exercise.", .continueWorkout), ("I think I’m done.", .endWorkout),
            ("I’m not sure.", .unclear), ("Continue the meeting.", .unclear), ("", .unclear),
            ("Let's continue the workout. I feel dizzy.", .unclear),
        ]
        for (input, expected) in cases {
            let decision = await WorkoutSafetyAnswer.resolve(input, hosted: fallback)
            XCTAssertEqual(decision, expected, input)
        }
        let offline = await WorkoutSafetyAnswer.resolve("Carry on", hosted: nil)
        XCTAssertEqual(offline, .unclear)
        let failed = await WorkoutSafetyAnswer.resolve("Carry on", hosted: { _ in throw URLError(.timedOut) })
        XCTAssertEqual(failed, .unclear)
    }

    @MainActor
    private func session() async throws -> (AppModel, WorkoutController, WorkoutStore) {
        let store = WorkoutStore(owner: UUID().uuidString, base: FileManager.default.temporaryDirectory.appending(path: "Workout Test Support"))
        let app = AppModel(repository: MockPTRepository(), workoutStore: store)
        await app.loadHome()
        func move(_ name: String, mode: TrackingMode = .reps, sets: Int = 3, visible: Int = 10, position: Int,
                  band: String? = nil, weight: Double? = nil) -> RoutineItem {
            RoutineItem(id: UUID(), exercise: Exercise(id: UUID(), name: name, trackingMode: mode), position: position,
                        targetSets: sets, targetReps: mode == .reps ? visible : nil,
                        targetDurationSeconds: mode == .duration ? visible : nil,
                        targetBandResistance: band, targetWeightValue: weight, targetWeightUnit: weight == nil ? nil : .lb)
        }
        app.routine = Routine(id: UUID(), scheduledFor: .now, routineItems: [
            move("Band external rotation", position: 0, band: "Red band"),
            move("Wall slide (facing wall)", position: 1),
            move("Wall slide (facing forward)", position: 2),
            move("Side plank", mode: .duration, visible: 30, position: 3),
            move("Dumbbell row", visible: 12, position: 4, weight: 10),
        ])
        XCTAssertTrue(app.beginWorkout())
        let draft = try XCTUnwrap(app.workoutDraft)
        return (app, WorkoutController(app: app, draft: draft), store)
    }

    @MainActor
    private func interpret(_ phrase: String, with controller: WorkoutController) throws -> WorkoutInterpretation {
        try XCTUnwrap(WorkoutInterpreter.local(phrase, in: controller.draft), "Couldn’t interpret \(phrase)")
    }

    @MainActor
    private func apply(_ command: WorkoutInterpretation, phrase: String? = nil, with controller: WorkoutController) {
        var capture = WorkoutCapture(id: UUID(), itemID: controller.draft.currentID, startedAt: .now)
        capture.transcript = phrase
        controller.applyInterpretation(command, recording: capture)
    }
}


private actor WorkoutHostedProbe {
    private(set) var requests: [WorkoutInterpretationRequest] = []

    func interpret(_ request: WorkoutInterpretationRequest) throws -> WorkoutInterpretation {
        requests.append(request)
        return WorkoutInterpretation([
            WorkoutCommand(intent: .logSets, defaults: WorkoutValues(reps: 12, bandResistance: "Red band")),
            WorkoutCommand(intent: .symptom, symptom: "My shoulder hurts"),
        ])
    }
}
