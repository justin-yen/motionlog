import SwiftUI

struct WorkoutMovesSheet: View {
    @ObservedObject var controller: WorkoutController
    @State private var selected: UUID?

    var body: some View {
        let draft = controller.draft
        let item = draft.items.first { $0.id == (selected ?? draft.currentID) } ?? draft.current
        let move = draft.move(item)
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        WorkoutTitle(text: "Moves.", size: 34)
                        Spacer()
                        Button("Close") { controller.sheet = nil }
                            .font(.subheadline.weight(.heavy))
                            .frame(minHeight: 44)
                    }
                    Text("\(draft.handledCount) of \(draft.items.count) handled")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.muted)
                        .padding(.bottom, 12)
                    InkRule()
                    ForEach(draft.items) { item in
                        let move = draft.move(item)
                        Button { selected = item.id } label: {
                            HStack(spacing: 12) {
                                WorkoutMoveMark(status: move.workoutMark(for: item))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.exercise.name).font(.headline.weight(.heavy))
                                    Text(move.orderedSets.isEmpty && !item.isComplete ? item.workoutTargetText : move.resultLabel(for: item))
                                        .font(.footnote.weight(.semibold)).foregroundStyle(AppTheme.muted)
                                }
                                Spacer(minLength: 4)
                                if item.id == (selected ?? draft.currentID) {
                                    Image(systemName: "checkmark").font(.subheadline.weight(.heavy))
                                }
                            }
                            .frame(minHeight: 59)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(item.id == (selected ?? draft.currentID) ? .isSelected : [])
                        HairRule()
                    }
                }
                .padding(24)
                .padding(.top, 14)
            }
            VStack(spacing: 7) {
                if controller.mic == .ready {
                    Button("Read remaining moves aloud", action: controller.readMoves)
                        .font(.footnote.weight(.heavy))
                        .frame(minHeight: 36)
                }
                WorkoutMicButton(controller: controller, variant: .sheet, answer: true)
                if let selectedItem = draft.items.first(where: { $0.id == selected }) {
                    Button("Start \(selectedItem.exercise.name)") { controller.navigate(selectedItem) }
                        .buttonStyle(SignButtonStyle(kind: .ink))
                }
                if !move.isHandled(for: item) {
                    Button(move.doneSets.isEmpty ? "Skip this move" : "Skip remaining sets") {
                        controller.sheet = nil
                        controller.skip(item, remaining: !move.doneSets.isEmpty)
                    }
                    .font(.subheadline.weight(.heavy))
                    .underline()
                    .frame(minHeight: 44)
                }
                HStack {
                    Button("Previous move") { controller.moveRelative(-1) }
                        .disabled(draft.items.first?.id == draft.currentID)
                    Spacer()
                    Button("Next move") { controller.moveRelative(1) }
                        .disabled(draft.items.last?.id == draft.currentID)
                }
                .font(.footnote.weight(.heavy))
                .frame(minHeight: 36)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 10)
        }
        .foregroundStyle(AppTheme.ink)
    }
}

struct WorkoutSafetySheet: View {
    @ObservedObject var controller: WorkoutController

    var body: some View {
        if let safety = controller.draft.safety,
           let item = controller.draft.items.first(where: { $0.id == safety.itemID }) {
            let move = controller.draft.move(item)
            let next = controller.draft.nextPending(after: item.id)
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    SignLabel(safety.redFlag ? "Stop exercising" : "Symptom noted", color: AppTheme.sign)
                    Text("“\(safety.text)”")
                        .font(.largeTitle.weight(.heavy))
                        .foregroundStyle(.white)
                        .accessibilityAddTraits(.isHeader)
                    if safety.redFlag {
                        Text("Stop and rest now. If it’s severe, sudden, or comes with chest pain or trouble breathing, call 911.")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(AppTheme.inkMuted)
                        Button("End workout and review", action: controller.review)
                            .buttonStyle(SignButtonStyle())
                        secondary("I’m okay, keep paused", action: controller.keepPausedAfterSymptom)
                    } else {
                        if let last = move.doneSets.last, move.sets.values.contains(where: \.skipped) {
                            let skipped = move.sets.values.count(where: \.skipped)
                            let otherSets = skipped == 1 ? "The other set is marked skipped." : "The other \(skipped) sets are marked skipped."
                            Text("\(item.exercise.name) stopped after set \(last.index)\(last.values.quantityText.map { " (\($0))" } ?? ""). \(otherSets)")
                                .font(.body.weight(.semibold))
                        }
                        if let note = item.exercise.ptNote, !note.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                SignLabel("From your PT", color: AppTheme.sign)
                                Text(note).font(.subheadline)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppTheme.inkSoft, in: RoundedRectangle(cornerRadius: 10))
                        }
                        Text("MotionLog can’t assess symptoms. If it’s sharp, getting worse, or doesn’t settle, stop and contact your PT.")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.inkMuted)
                        let continueLabel = controller.draft.phase == .review ? "Continue reviewing" : next.map { "Continue to \($0.exercise.name)" } ?? "Keep going"
                        Button(continueLabel, action: controller.continueAfterSymptom)
                            .font(.subheadline.weight(.heavy))
                            .foregroundStyle(AppTheme.ink)
                            .padding(14)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .background(AppTheme.sign, in: RoundedRectangle(cornerRadius: 14))
                        secondary("End workout", action: controller.review)
                        if controller.draft.phase != .paused {
                            WorkoutMicButton(controller: controller, variant: .sheet, answer: true)
                        }
                    }
                }
                .padding(24)
                .padding(.top, 20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(AppTheme.paper)
            .background(AppTheme.ink.ignoresSafeArea())
        }
    }

    private func secondary(_ text: String, action: @escaping () -> Void) -> some View {
        Button(text, action: action)
            .font(.subheadline.weight(.heavy))
            .foregroundStyle(AppTheme.paper)
            .frame(maxWidth: .infinity, minHeight: 54)
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(AppTheme.paper, lineWidth: 1.5))
    }
}

struct WorkoutReviewView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var controller: WorkoutController
    let save: () -> Void

    var body: some View {
        let draft = controller.draft
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Button(action: controller.resume) {
                        Label("Keep going", systemImage: "chevron.left")
                            .font(.subheadline.weight(.heavy))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.canInteract)
                    Spacer()
                    Text(workoutTime(draft.elapsed(at: .now)))
                        .font(.subheadline.weight(.heavy).monospacedDigit())
                        .foregroundStyle(AppTheme.muted)
                }
                WorkoutTitle(text: "Review it.", size: 38)
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(draft.loggedMoveCount) of \(draft.items.count) moves · \(draft.setCount) \(draft.setCount == 1 ? "set" : "sets")")
                            .font(.headline.weight(.heavy))
                        let details = ["\(draft.skippedCount) skipped", "\(draft.symptomCount) \(draft.symptomCount == 1 ? "symptom" : "symptoms") noted"]
                        Text(details.joined(separator: " · ")).font(.footnote.weight(.semibold)).foregroundStyle(AppTheme.muted)
                    }
                    Spacer()
                    workoutIconButton("speaker.wave.2", label: "Read workout summary", action: controller.speakSummary)
                }
                .padding(.vertical, 9)
                InkRule()
                ForEach(draft.items) { item in
                    Button {
                        controller.open(.edit(item.id))
                    } label: {
                        WorkoutReviewRow(item: item, move: draft.move(item))
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.canInteract)
                    .accessibilityIdentifier("workout.review.\(item.exercise.name)")
                    HairRule()
                }
                if let receipt = draft.receipt, receipt.kind == .action, draft.canUndo, controller.canInteract {
                    Button { controller.undo() } label: { Label("Undo last action", systemImage: "arrow.uturn.backward") }
                        .font(.subheadline.weight(.heavy))
                        .frame(minHeight: 44)
                }
                ForEach(draft.keptCaptures) { capture in
                    keptRow(capture, in: draft)
                    HairRule()
                }
                ForEach(draft.captures.values.filter { $0.disposition == .noted }.sorted { $0.startedAt < $1.startedAt }) { capture in
                    VStack(alignment: .leading, spacing: 6) {
                        SignLabel("Kept as note")
                        if let item = draft.items.first(where: { $0.id == capture.itemID }) { Text(item.exercise.name).font(.headline) }
                        if let text = capture.transcript { Text(text).font(.subheadline) }
                        Button("Play recording") { controller.play(capture.id) }.font(.subheadline.weight(.heavy))
                    }
                    .padding(.vertical, 12)
                    HairRule()
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 14)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 7) {
                if let question = controller.question {
                    WorkoutQuestionCard(question: question, choose: controller.choose)
                } else if let receipt = draft.receipt, receipt.kind == .failure, controller.mic == .failed {
                    WorkoutFailureMessage(receipt: receipt, controller: controller)
                }
                if let error = app.workoutError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(AppTheme.disabledFill, in: RoundedRectangle(cornerRadius: 10))
                }
                HStack(spacing: 10) {
                    WorkoutMicButton(controller: controller, variant: .square, off: !controller.canInteract || controller.sheet != nil)
                    Button(app.isSavingWorkout ? "Saving…" : draft.saveRequest == nil ? "Save to History" : "Retry Save", action: save)
                        .buttonStyle(SignButtonStyle(kind: .ink))
                        .disabled(app.isSavingWorkout)
                }
                if controller.canInteract {
                    Button("Discard workout", action: controller.askDiscard)
                        .font(.footnote.weight(.heavy))
                        .foregroundStyle(AppTheme.muted)
                        .underline()
                        .frame(minHeight: 35)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            .background(AppTheme.paper)
        }
    }

    private func keptRow(_ capture: WorkoutCapture, in draft: WorkoutDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SignLabel("Kept for review")
            if let item = draft.items.first(where: { $0.id == capture.itemID }) {
                Text(item.exercise.name).font(.headline.weight(.heavy))
                if let text = capture.transcript {
                    Text(text).font(.subheadline).foregroundStyle(AppTheme.muted)
                }
                HStack(spacing: 16) {
                    Button("Play") { controller.play(capture.id) }
                    Button("Type it") { controller.showManual(item: item, audioID: capture.id) }
                    Button("Keep as note") {
                        controller.keepAsNote(capture, for: item)
                    }
                }
                .font(.footnote.weight(.heavy))
                .frame(minHeight: 44)
                .disabled(!controller.canInteract)
            }
        }
        .padding(.vertical, 12)
    }
}

private struct WorkoutReviewRow: View {
    let item: RoutineItem
    let move: WorkoutMove

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            WorkoutMoveMark(status: move.workoutMark(for: item))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) { name; Spacer(minLength: 6); target }
                    VStack(alignment: .leading, spacing: 2) { name; target }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        blocks
                        Spacer(minLength: 1)
                        badge
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 50, maximum: 65), spacing: 6)], alignment: .leading, spacing: 6) { blocks }
                        badge
                    }
                }
                if let detail = sharedDetails {
                    Text(detail).font(.footnote.weight(.semibold)).foregroundStyle(AppTheme.muted)
                }
                ForEach(move.orderedSets) { set in
                    if let note = set.values.note { labeled("Note", "Set \(set.index) · \(note)") }
                }
                if let symptom = move.symptomText {
                    labeled("Symptom", "“\(symptom)”")
                }
            }
        }
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var name: some View {
        Text(item.exercise.name).font(.headline.weight(.heavy)).fixedSize(horizontal: false, vertical: true)
    }

    private var target: some View {
        Text(item.workoutTargetText).font(.caption.weight(.semibold)).foregroundStyle(AppTheme.muted)
    }

    private var badge: some View {
        WorkoutBadge(text: move.sets.isEmpty && !item.isComplete ? "Pending" : move.resultLabel(for: item),
                     status: move.workoutMark(for: item))
    }

    private var resistanceVaries: Bool { Set(move.doneSets.map { $0.values.resistance }).count > 1 }

    private var sharedDetails: String? {
        var details: [String] = []
        if !resistanceVaries, let resistance = move.doneSets.first?.values.resistance { details.append(resistance) }
        if let pain = move.doneSets.compactMap(\.values.pain).max() { details.append("Pain \(pain)") }
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    private var blocks: some View {
        ForEach(move.orderedSets) { set in
            let changed = resistanceVaries && set.values.resistance != move.doneSets.first?.values.resistance
            WorkoutReviewSetBlock(set: set, short: set.isShort(for: item), changed: changed, showResistance: resistanceVaries)
        }
    }

    private func labeled(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            WorkoutBadge(text: label, status: nil)
            Text(value).font(.footnote.weight(.medium))
        }
    }
}

private struct WorkoutReviewSetBlock: View {
    let set: WorkoutSet
    let short: Bool
    let changed: Bool
    let showResistance: Bool

    private var text: String {
        if set.skipped { return "–" }
        if let reps = set.values.reps { return String(reps) }
        if let time = set.values.durationSeconds { return "\(time)s" }
        return "✓"
    }

    private var accessibilityText: String {
        var parts = ["Set \(set.index)", set.skipped ? "skipped" : set.values.quantityText ?? "logged"]
        if short { parts.append("short") }
        if let resistance = set.values.resistance { parts.append(resistance) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        let ink = set.skipped ? AppTheme.muted : short ? AppTheme.done : Color.white
        let outline = changed ? AppTheme.sign : set.skipped ? AppTheme.hair : AppTheme.done
        let stroke = StrokeStyle(lineWidth: changed ? 2.5 : 1.5, dash: set.skipped ? [4, 3] : [])
        VStack(spacing: 2) {
            Text(text).font(.subheadline.weight(.heavy).monospacedDigit())
            if showResistance, let resistance = set.values.resistance {
                Text(resistance).font(.caption2.weight(changed ? .black : .semibold))
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 6)
        .frame(minWidth: 32, minHeight: 29)
        .background(set.skipped || short ? AppTheme.paper : AppTheme.done, in: shape)
        .overlay(shape.strokeBorder(outline, style: stroke))
        .accessibilityLabel(accessibilityText)
    }
}

struct WorkoutMoveMark: View {
    let status: AdherenceStatus?

    var body: some View {
        if let status { StatusMark(status: status) }
        else { Circle().strokeBorder(AppTheme.hair, lineWidth: 2).frame(width: 26, height: 26) }
    }
}

struct WorkoutManualSheet: View {
    @ObservedObject var controller: WorkoutController
    let item: RoutineItem
    let index: Int
    let audioID: UUID?
    @State private var values: WorkoutValues

    init(controller: WorkoutController, item: RoutineItem, index: Int, audioID: UUID?) {
        self.controller = controller
        self.item = item
        self.index = index
        self.audioID = audioID
        let old = controller.draft.move(item).sets[index].flatMap { $0.skipped ? nil : $0.values }
        let parsed = audioID.flatMap { controller.draft.captures[$0]?.interpretation?.commands.first?.defaults }
        let initial = (old ?? item.manualWorkoutValues).applying(parsed ?? WorkoutValues())
        _values = State(initialValue: initial)
    }

    var body: some View {
        let old = controller.draft.move(item).sets[index]
        let editing = old?.skipped == false
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    SignLabel("\(editing ? "Edit" : "Log") set \(index)")
                    Spacer()
                    Button("Close") { controller.sheet = nil }
                        .font(.subheadline.weight(.heavy))
                        .frame(minHeight: 44)
                }
                WorkoutTitle(text: item.exercise.name, size: 29)
                Text("Target \(item.workoutTargetText)").font(.subheadline.weight(.semibold)).foregroundStyle(AppTheme.muted)
                WorkoutSetFields(item: item, values: $values)
                if let audioID {
                    Button { controller.play(audioID) } label: { Label("Play recording", systemImage: "play.circle") }
                        .font(.subheadline.weight(.heavy))
                        .frame(minHeight: 44)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            Button(editing ? "Save set \(index)" : "Log set \(index)") {
                controller.saveManual(item: item, index: index, values: values, audioID: audioID)
            }
            .buttonStyle(SignButtonStyle())
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            .background(AppTheme.paper)
        }
    }
}

private struct WorkoutSetFields: View {
    let item: RoutineItem
    @Binding var values: WorkoutValues

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SignLabel(item.workoutMode == .duration ? "Duration" : "Reps")
            quantityStepper(item: item, value: item.workoutMode == .duration ? $values.durationSeconds : $values.reps)
            if item.workoutMode == .reps {
                Toggle("Each side", isOn: Binding(get: { values.eachSide == true }, set: { values.eachSide = $0 }))
                    .font(.subheadline.weight(.semibold))
            }
            if item.targetWeightValue != nil || values.weightValue != nil || item.targetBandResistance == nil {
                SignLabel("Weight")
                HStack(spacing: 8) {
                    StepperField(
                        value: Binding(get: { values.weightValue.map { Int(($0 * 100).rounded()) } }, set: {
                            values.weightValue = $0.map { Double($0) / 100 }
                            if values.weightValue != nil, values.weightUnit == nil { values.weightUnit = item.targetWeightUnit ?? .lb }
                        }),
                        range: 0...99_999_999, step: 100, accessibilityName: "Weight", format: { (Double($0) / 100).formatted() }
                    )
                    UnitToggle(selection: Binding(get: { values.weightUnit ?? item.targetWeightUnit ?? .lb }, set: { values.weightUnit = $0 }))
                }
                if values.weightValue != nil {
                    Button("Clear weight") { values.weightValue = nil; values.weightUnit = nil }
                        .font(.caption.weight(.heavy))
                }
            }
            if item.targetBandResistance != nil || values.bandResistance != nil || item.targetWeightValue == nil {
                SignLabel("Band")
                TextField("Optional", text: stringBinding($values.bandResistance))
                    .accessibilityLabel("Band")
                    .textInputAutocapitalization(.sentences)
                    .signField(height: 46)
            }
            PainScale(value: painBinding($values.pain))
            SignLabel("Note")
            TextField("Optional", text: stringBinding($values.note), axis: .vertical)
                .lineLimit(2...5)
                .signField(height: 54)
        }
    }
}

struct WorkoutEditSheet: View {
    @ObservedObject var app: AppModel
    @ObservedObject var controller: WorkoutController
    let item: RoutineItem
    @State private var drafts: [Int: WorkoutSet] = [:]
    @State private var newSymptom: String?
    @State private var expanded: Set<Int> = []

    var body: some View {
        let move = controller.draft.move(item)
        let maxIndex = max(item.workoutSetCount, move.sets.keys.max() ?? 0)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                WorkoutTitle(text: item.exercise.name, size: 29)
                Text("Target \(item.workoutTargetText)")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(AppTheme.muted)
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(1...maxIndex, id: \.self) { index in
                        if let latest = drafts[index] ?? move.sets[index], !latest.skipped {
                            HStack {
                                SignLabel("Set \(index)")
                                if let old = move.sets[index]?.previousQuantity ?? (drafts[index] != nil ? move.sets[index]?.values.quantity : nil),
                                   old != latest.values.quantity {
                                    Text("\(old)").strikethrough().font(.footnote.weight(.heavy)).foregroundStyle(AppTheme.muted)
                                }
                                Spacer()
                                Button(expanded.contains(index) ? "Hide details" : "Details") {
                                    if !expanded.insert(index).inserted { expanded.remove(index) }
                                }
                                .font(.footnote.weight(.heavy))
                                .frame(minHeight: 35)
                            }
                            let values = valuesBinding(index: index)
                            if expanded.contains(index) {
                                WorkoutSetFields(item: item, values: values)
                            } else {
                                quantityStepper(item: item, value: item.workoutMode == .duration ? values.durationSeconds : values.reps)
                            }
                        } else {
                            HStack {
                                SignLabel("Set \(index)")
                                Spacer()
                                Button(move.sets[index]?.skipped == true ? "Skipped · add" : "Pending · add") {
                                    let performedAt = move.sets[index]?.performedAt ?? .now
                                    var replacement = move.sets[index] ?? WorkoutSet(index: index, performedAt: performedAt)
                                    replacement.skipped = false
                                    replacement.values = item.manualWorkoutValues
                                    drafts[index] = replacement
                                }
                                .font(.subheadline.weight(.heavy))
                                .frame(minHeight: 44)
                            }
                            .padding(.horizontal, 12)
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppTheme.hair, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])))
                        }
                    }
                }
                SignLabel("Symptom, in your words")
                TextField("Optional", text: Binding(get: { newSymptom ?? move.symptomText ?? "" }, set: { newSymptom = $0 }), axis: .vertical)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Symptom, in your words")
                    .lineLimit(1...4)
                    .signField(height: 52)
                if let index = (Array(drafts.values) + move.doneSets).filter({ !$0.skipped }).map(\.index).max(),
                   !expanded.contains(index) {
                    PainScale(value: painBinding(valuesBinding(index: index).pain))
                }
            }
            .padding(24)
            .padding(.top, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if let question = controller.question {
                    WorkoutQuestionCard(question: question, choose: controller.choose)
                } else if let receipt = controller.draft.receipt, receipt.kind == .failure, controller.mic == .failed {
                    WorkoutFailureMessage(receipt: receipt, controller: controller)
                }
                HStack(spacing: 10) {
                    WorkoutMicButton(controller: controller, variant: .square)
                    Button("Done") {
                        controller.saveReviewEdit(item: item, replacements: Array(drafts.values),
                                                  symptomText: newSymptom ?? move.symptomText)
                    }
                    .buttonStyle(SignButtonStyle())
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 6)
            .background(AppTheme.paper)
        }
    }

    private func valuesBinding(index: Int) -> Binding<WorkoutValues> {
        Binding(
            get: { drafts[index]?.values ?? controller.draft.move(item).sets[index]?.values ?? item.manualWorkoutValues },
            set: {
                var replacement = drafts[index] ?? controller.draft.move(item).sets[index] ?? WorkoutSet(index: index, performedAt: .now)
                replacement.skipped = false
                replacement.values = $0
                drafts[index] = replacement
            }
        )
    }
}

private struct WorkoutFailureMessage: View {
    let receipt: WorkoutReceipt
    let controller: WorkoutController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(receipt.title, systemImage: "exclamationmark.circle").font(.footnote.weight(.heavy))
            HStack(spacing: 16) {
                Button("Try again") { controller.tapMic() }
                Button("Type it") { controller.editReceipt(receipt) }
            }
            .font(.footnote.weight(.heavy))
            .frame(minHeight: 32)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.disabledFill, in: RoundedRectangle(cornerRadius: 10))
    }
}

@MainActor
private func quantityStepper(item: RoutineItem, value: Binding<Int?>) -> some View {
    let isTime = item.workoutMode == .duration
    return StepperField(value: value, range: 1...Int(Int32.max),
                        step: isTime ? 5 : 1, accessibilityName: isTime ? "Seconds" : "Reps",
                        format: { isTime ? "\($0) sec" : "\($0) reps" })
}

private func stringBinding(_ value: Binding<String?>) -> Binding<String> {
    Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
}

private func painBinding(_ value: Binding<Int?>) -> Binding<Double?> {
    Binding(get: { value.wrappedValue.map(Double.init) }, set: { value.wrappedValue = $0.map(Int.init) })
}
