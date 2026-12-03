import SwiftUI

struct WorkoutSessionView: View {
    @ObservedObject var app: AppModel
    @StateObject private var controller: WorkoutController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @GestureState private var draggingScroll = false
    let openReview: Bool
    let isNew: Bool

    init(app: AppModel, draft: WorkoutDraft, openReview: Bool, isNew: Bool) {
        self.app = app
        self.openReview = openReview
        self.isNew = isNew
        _controller = StateObject(wrappedValue: WorkoutController(app: app, draft: draft))
    }

    var body: some View {
        Group {
            if controller.draft.phase == .review || controller.draft.saveRequest != nil {
                WorkoutReviewView(app: app, controller: controller, save: save)
            } else {
                workout
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(AppTheme.ink)
        .background(AppTheme.paper.ignoresSafeArea())
        .sheet(item: $controller.sheet, onDismiss: controller.sheetDismissed) { sheet in
            content(for: sheet)
                .presentationDragIndicator(.visible)
                .presentationBackground(AppTheme.paper)
        }
        .onAppear { controller.appear(openReview: openReview, isNew: isNew) }
        .onDisappear { controller.disappeared() }
        .task(id: controller.draft.phase) {
            guard controller.draft.phase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                _ = app.recordWorkoutEvent(.checkpoint)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { controller.backgrounded() }
        }
        .onChange(of: app.workoutDraft?.id) { _, id in
            if id != controller.initial.id { dismiss() }
        }
        .onChange(of: controller.mic) { _, mic in
            guard UIAccessibility.isVoiceOverRunning else { return }
            switch mic {
            case .thinking: UIAccessibility.post(notification: .announcement, argument: "Thinking")
            case .failed: UIAccessibility.post(notification: .announcement, argument: "Try again or type")
            default: break
            }
        }
    }

    private var workout: some View {
        let draft = controller.draft
        return VStack(spacing: 0) {
            topBar(draft)
                .padding(.horizontal, 24)
            trackScrolling(ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    progress(draft)
                    if controller.offline {
                        Label("Offline · simple commands only. Everything is saved on this phone.", systemImage: "wifi.slash")
                            .font(.footnote.weight(.bold))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppTheme.disabledFill, in: RoundedRectangle(cornerRadius: 10))
                    }
                    ladder(draft)
                        .opacity(controller.preview == nil && controller.question == nil ? 1 : 0.42)
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 12)
            })
            .defaultScrollAnchor(.top)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 10) {
                    if let preview = controller.preview {
                        interpretationPanel(preview)
                    } else if let question = controller.question {
                        WorkoutQuestionCard(question: question, choose: controller.choose)
                    } else if let receipt = draft.receipt {
                        receiptCard(receipt)
                    }
                    if let destination = controller.countdownDestination {
                        countdown(destination)
                    }
                    if let error = app.workoutError {
                        HStack(alignment: .top) {
                            Label(error, systemImage: "exclamationmark.circle")
                                .font(.footnote.weight(.semibold))
                            Spacer(minLength: 2)
                            Button { app.workoutError = nil } label: { Image(systemName: "xmark.circle.fill") }
                                .accessibilityLabel("Dismiss message")
                        }
                        .padding(10)
                        .background(AppTheme.disabledFill, in: RoundedRectangle(cornerRadius: 10))
                    }
                    dock
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 4)
                .background(AppTheme.paper)
            }
        }
        .allowsHitTesting(draft.phase != .paused)
        .accessibilityHidden(draft.phase == .paused)
        .overlay {
            if draft.phase == .paused { pauseOverlay(draft) }
        }
    }

    private func topBar(_ draft: WorkoutDraft) -> some View {
        HStack(spacing: 8) {
            Button(action: controller.review) {
                Label("End", systemImage: "xmark")
                    .font(.subheadline.weight(.heavy))
                    .padding(.horizontal, 11)
                    .frame(minHeight: 34)
                    .overlay(Capsule().strokeBorder(AppTheme.ink, lineWidth: 2))
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("\(workoutTime(draft.elapsed(at: context.date))) · \(draft.handledCount)/\(draft.items.count) moves")
                    .font(.subheadline.weight(.heavy).monospacedDigit())
                    .foregroundStyle(AppTheme.muted)
                    .multilineTextAlignment(.center)
                    .accessibilityLabel("\(draft.handledCount) of \(draft.items.count) moves handled")
            }
            Spacer(minLength: 0)
            workoutIconButton("pause.fill", label: "Pause workout", action: controller.pause)
        }
    }

    private func progress(_ draft: WorkoutDraft) -> some View {
        HStack(spacing: 5) {
            ForEach(draft.items) { item in
                let move = draft.move(item)
                let status = move.workoutMark(for: item)
                let current = item.id == draft.currentID && !move.isHandled(for: item)
                ZStack {
                    RoundedRectangle(cornerRadius: 3).fill(status == .complete ? AppTheme.done : AppTheme.disabledFill)
                    if current {
                        Canvas { context, size in
                            var path = Path()
                            for offset in stride(from: -size.height, through: size.width, by: 7) {
                                path.move(to: CGPoint(x: offset, y: size.height))
                                path.addLine(to: CGPoint(x: offset + size.height, y: 0))
                            }
                            context.stroke(path, with: .color(AppTheme.ink), lineWidth: 2)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    RoundedRectangle(cornerRadius: 3).strokeBorder(
                        current ? AppTheme.ink : status == .partial ? AppTheme.done : AppTheme.hair,
                        style: StrokeStyle(lineWidth: current || status == .partial ? 2 : 1, dash: status == .skipped ? [4, 3] : [])
                    )
                }
                .frame(height: 9)
            }
        }
        .accessibilityHidden(true)
    }

    private func ladder(_ draft: WorkoutDraft) -> some View {
        let item = draft.current
        let move = draft.move(item)
        let position = (draft.items.firstIndex { $0.id == item.id } ?? 0) + 1
        let next = move.nextSet(for: item)
        let complete = next > item.workoutSetCount
        let maxIndex = max(item.workoutSetCount, move.sets.keys.max() ?? 0)
        return VStack(alignment: .leading, spacing: 8) {
            let completedLabel = item.workoutSetCount == 1 ? "Set complete" : "All \(item.workoutSetCount) sets"
            Eyebrow(text: "Move \(position) of \(draft.items.count) · " + (complete ? completedLabel : "Set \(next) of \(item.workoutSetCount)"))
            WorkoutTitle(text: item.exercise.name, size: item.exercise.name.count > 20 ? 36 : 42)
            Text("Target \(item.workoutTargetText)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.muted)
                .padding(.bottom, 5)
            LazyVStack(spacing: 8) {
                ForEach(1...maxIndex, id: \.self) { index in
                    let fresh = draft.receipt?.kind == .action && draft.receipt?.itemID == item.id
                        && draft.receipt?.indexes.contains(index) == true
                    Button {
                        controller.showManual(item: item, index: index)
                    } label: {
                        WorkoutSlot(item: item, index: index, set: move.sets[index], isNext: !complete && next == index, fresh: fresh)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workout.set.\(index)")
                }
            }
        }
    }

    @ViewBuilder
    private func trackScrolling<Content: View>(_ scrollView: Content) -> some View {
        if #available(iOS 18.0, *) {
            scrollView.onScrollPhaseChange { _, phase in
                controller.scrollInteractionChanged(phase == .interacting || phase == .decelerating)
            }
        } else {
            scrollView
                .simultaneousGesture(DragGesture(minimumDistance: 8).updating($draggingScroll) { _, dragging, _ in
                    dragging = true
                })
                .onChange(of: draggingScroll) { _, dragging in controller.scrollInteractionChanged(dragging) }
        }
    }

    private func countdown(_ destination: WorkoutCountdownDestination) -> some View {
        TimelineView(.animation(minimumInterval: 0.1)) { context in
            let deadline = controller.countdownDeadline
            let remaining = max(0, deadline?.timeIntervalSince(context.date) ?? controller.pausedCountdown ?? 0)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.right.circle.fill")
                    let seconds = "\(Int(ceil(remaining))) s"
                    let title = switch destination {
                    case .move(let next): "Next: \(next.exercise.name) · \(seconds)"
                    case .review: "Workout ends in \(seconds)"
                    }
                    Text(title + (deadline == nil ? " · Paused" : ""))
                        .font(.subheadline.weight(.heavy))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("workout.next-countdown")
                    Button("Stay", action: controller.stay)
                        .font(.subheadline.weight(.heavy))
                        .padding(.horizontal, 6)
                        .frame(minHeight: 44)
                }
                ProgressView(value: remaining, total: WorkoutController.reviewSeconds)
                    .tint(AppTheme.ink)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 7)
            .background(AppTheme.disabledFill, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var dock: some View {
        HStack(spacing: 9) {
            dockButton("Type", systemImage: "keyboard") { controller.showManual() }
            WorkoutMicButton(controller: controller, variant: .dock, off: controller.sheet != nil, paused: controller.draft.phase == .paused)
            dockButton("Moves", systemImage: "list.bullet") { controller.open(.moves) }
        }
        .disabled(!controller.canInteract)
        .overlay(alignment: .top) {
            if controller.showTip {
                Text("Tap the mic and say what you did")
                    .font(.caption.weight(.heavy))
                    .foregroundStyle(AppTheme.paper)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .background(AppTheme.ink, in: Capsule())
                    .offset(y: -24)
                    .allowsHitTesting(false)
            }
        }
    }

    private func dockButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: systemImage).font(.title3.weight(.bold))
                Text(title).font(.caption.weight(.heavy))
            }
            .frame(minWidth: 49, minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func interpretationPanel(_ preview: WorkoutPreview) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SignLabel("Logging")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 87), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(Array(preview.chips.enumerated()), id: \.offset) { _, chip in
                    Text(chip)
                        .font(.caption.weight(.heavy))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(AppTheme.disabledFill, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hair))
                }
            }
            if !preview.notes.isEmpty {
                SignLabel("Note", color: AppTheme.muted)
                ForEach(preview.notes, id: \.self) { Text($0).font(.subheadline) }
            }
        }
        .padding(12)
        .signCard(fill: AppTheme.paper, offset: 3)
        .accessibilityElement(children: .combine)
    }

    private func receiptCard(_ receipt: WorkoutReceipt) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let oldAndNew = receipt.title.range(of: #"\d+ → \d+"#, options: .regularExpression),
               let old = receipt.title[oldAndNew].split(separator: " ").first {
                let rest = receipt.title[oldAndNew.lowerBound...].dropFirst(old.count)
                (Text(receipt.title[..<oldAndNew.lowerBound]) + Text(old).strikethrough() + Text(rest))
                    .font(.subheadline.weight(.heavy))
            } else {
                Label(receipt.title, systemImage: receipt.kind == .failure ? "exclamationmark.circle" : "checkmark.circle.fill")
                    .font(.subheadline.weight(.heavy))
            }
            if let line = receipt.spoken {
                Label("“\(line)”", systemImage: "speaker.wave.2")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.muted)
            }
            ForEach(Array(receipt.notes.enumerated()), id: \.offset) { _, note in
                Text(note).font(.footnote)
            }
            if receipt.kind != .info || controller.draft.canUndo {
                HStack(spacing: 16) {
                    if receipt.kind == .failure {
                        Button("Try again") { controller.tapMic() }
                        Button("Type it") { controller.editReceipt(receipt) }
                    } else if receipt.kind == .kept, let id = receipt.audioID {
                        Button("Play") { controller.play(id) }
                        Button("Edit") { controller.editReceipt(receipt) }
                    } else {
                        Button { controller.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                            .disabled(!controller.draft.canUndo)
                        if receipt.kind == .action {
                            Button { controller.editReceipt(receipt) } label: { Label("Edit", systemImage: "pencil") }
                        }
                    }
                }
                .font(.footnote.weight(.heavy))
                .buttonStyle(.borderless)
                .frame(minHeight: 31, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(AppTheme.paper, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hair, lineWidth: 1))
    }

    private func pauseOverlay(_ draft: WorkoutDraft) -> some View {
        ZStack {
            AppTheme.ink.opacity(0.44).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                Label("Paused", systemImage: "pause.circle.fill").font(.largeTitle.weight(.heavy))
                Text(workoutTime(draft.elapsed(at: .now)))
                    .font(.title2.weight(.heavy).monospacedDigit())
                    .foregroundStyle(AppTheme.muted)
                Text("Up next: \(draft.current.exercise.name), set \(draft.move(draft.current).nextSet(for: draft.current)) of \(draft.current.workoutSetCount)")
                    .font(.subheadline.weight(.semibold))
                Button("Resume", action: controller.resume)
                    .buttonStyle(SignButtonStyle())
                Button("End workout", action: controller.review)
                    .font(.subheadline.weight(.heavy))
                    .underline()
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding(20)
            .signCard(fill: AppTheme.paper)
            .padding(28)
            .accessibilityAddTraits(.isModal)
        }
    }

    @ViewBuilder
    private func content(for sheet: WorkoutSheet) -> some View {
        switch sheet {
        case .moves:
            WorkoutMovesSheet(controller: controller)
                .presentationDetents([.large])
        case .safety:
            WorkoutSafetySheet(controller: controller)
                .presentationBackground(AppTheme.ink)
                .presentationDetents([.height(controller.draft.safety?.redFlag == true ? 380 : 550), .large])
                .interactiveDismissDisabled()
        case .discard:
            confirmation(
                title: "Discard this workout?",
                message: "\(controller.draft.setCount) logged \(controller.draft.setCount == 1 ? "set" : "sets")" +
                    (controller.draft.symptomCount == 0 ? "" : " and your symptom notes") + " will be deleted. This can’t be undone.",
                first: "Save instead", firstAction: { controller.review() },
                second: "Discard", secondAction: { _ = app.discardWorkout() }
            )
            .presentationDetents([.height(320), .large])
        case .pauseExpired:
            confirmation(title: "Still working out?", message: "Your workout has been paused for more than 30 minutes.",
                         first: "End workout", firstAction: controller.review,
                         second: "Resume", secondAction: { controller.sheet = nil; controller.resume() })
            .presentationDetents([.height(320), .large])
        case let .manual(id, index, audioID):
            if let item = controller.draft.items.first(where: { $0.id == id }) {
                WorkoutManualSheet(controller: controller, item: item, index: index, audioID: audioID)
                    .presentationDetents([.large])
            }
        case .edit(let id):
            if let item = controller.draft.items.first(where: { $0.id == id }) {
                WorkoutEditSheet(app: app, controller: controller, item: item)
                    .presentationDetents([.large])
            }
        }
    }

    private func confirmation(title: String, message: String, first: String, firstAction: @escaping () -> Void,
                              second: String, secondAction: @escaping () -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                WorkoutTitle(text: title, size: 28)
                Text(message).font(.subheadline.weight(.semibold)).foregroundStyle(AppTheme.muted)
                Button(first, action: firstAction).buttonStyle(SignButtonStyle(kind: .ink))
                Button(second, action: secondAction).buttonStyle(SignButtonStyle(kind: .ghost))
            }
            .padding(24)
            .padding(.top, 10)
        }
    }

    private func save() {
        controller.prepareForSave()
        Task { _ = await app.saveWorkout() }
    }
}

struct WorkoutTitle: View {
    let text: String
    @ScaledMetric private var size: CGFloat

    init(text: String, size: CGFloat) {
        self.text = text
        _size = ScaledMetric(wrappedValue: size, relativeTo: .largeTitle)
    }

    var body: some View {
        DisplayTitle(text: text, size: size)
    }
}

struct WorkoutSlot: View {
    let item: RoutineItem
    let index: Int
    let set: WorkoutSet?
    let isNext: Bool
    let fresh: Bool

    var body: some View {
        let skipped = set?.skipped == true
        let short = set?.isShort(for: item) == true
        let done = set != nil && !skipped && !short
        let shape = RoundedRectangle(cornerRadius: 13)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 13) {
                SignLabel("Set \(index)", color: done ? .white : AppTheme.muted)
                valueLine(done: done)
                Spacer(minLength: 4)
                marker(done: done, short: short, skipped: skipped)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SignLabel("Set \(index)", color: done ? .white : AppTheme.muted)
                    Spacer(minLength: 4)
                    marker(done: done, short: short, skipped: skipped)
                }
                valueLine(done: done)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 59)
        .background(done ? AppTheme.done : AppTheme.paper, in: shape)
        .overlay(shape.strokeBorder(short ? AppTheme.done : isNext ? AppTheme.ink : AppTheme.hair,
                                    style: StrokeStyle(lineWidth: short || isNext || skipped ? 2 : 1, dash: skipped ? [6, 4] : []))
            .allowsHitTesting(false))
        .overlay {
            if fresh { shape.strokeBorder(AppTheme.sign, lineWidth: 3).padding(-2).allowsHitTesting(false) }
        }
        .contentShape(shape)
        .accessibilityElement(children: .combine)
    }

    private func valueLine(done: Bool) -> some View {
        let target = item.workoutTarget.map { "\($0) \(item.workoutMode == .duration ? "sec" : "reps")" } ?? "As prescribed"
        let text = set.map { $0.skipped ? "Skipped" : $0.values.quantityText ?? "Logged" } ?? target
        let meta = set.map { set -> String in
            guard !set.skipped else { return "" }
            return [set.values.resistance, set.values.pain.map { "Pain \($0)" },
                    set.values.note.map { _ in "+ note" }, set.source == .typed ? "Typed" : nil]
                .compactMap { $0 }.joined(separator: " · ")
        } ?? ["target", item.manualWorkoutValues.resistance].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(text)
                    .font(.title3.weight(.heavy).monospacedDigit())
                    .foregroundStyle(done ? .white : set == nil && !isNext ? AppTheme.muted : AppTheme.ink)
                if let old = set?.previousQuantity, old != set?.values.quantity {
                    Text("\(old)").strikethrough()
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(done ? .white.opacity(0.85) : AppTheme.muted)
                        .accessibilityLabel("Changed from \(old)")
                }
            }
            if !meta.isEmpty {
                Text(meta)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(done ? .white : AppTheme.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func marker(done: Bool, short: Bool, skipped: Bool) -> some View {
        if done {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .accessibilityLabel("Done")
        } else if short {
            WorkoutBadge(text: "Short", status: .partial)
        } else if skipped {
            StatusMark(status: .skipped)
                .accessibilityHidden(true)
        } else if isNext {
            Text("NOW").font(.caption2.weight(.black))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(AppTheme.ink, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityLabel("Current set")
        }
    }
}

struct WorkoutBadge: View {
    let text: String
    let status: AdherenceStatus?

    var body: some View {
        let color = status == .skipped || status == nil ? AppTheme.muted : AppTheme.done
        return Text(text)
            .font(.caption2.weight(.heavy))
            .textCase(.uppercase)
            .foregroundStyle(status == .complete ? .white : color)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(status == .complete ? color : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(color, style: StrokeStyle(lineWidth: 1.4, dash: status == .skipped ? [4, 3] : [])))
    }
}

struct WorkoutQuestionCard: View {
    let question: WorkoutQuestion
    let choose: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SignLabel("Quick question", color: AppTheme.inkMuted)
            Text(question.text).font(.title3.weight(.heavy)).foregroundStyle(.white)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.ink, in: RoundedRectangle(cornerRadius: 14))
    }

    private var buttons: some View {
        ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
            Button(option.0) { choose(index) }
                .font(.subheadline.weight(.heavy))
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(AppTheme.paper, in: RoundedRectangle(cornerRadius: 9))
        }
    }
}

struct WorkoutMicButton: View {
    enum Variant { case dock, square, sheet }

    @ObservedObject var controller: WorkoutController
    let variant: Variant
    var off = false
    var paused = false
    var answer = false
    @State private var hold: Task<Void, Never>?
    @State private var holding = false
    @State private var touchStarted = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: active ? 0.1 : 1)) { timeline in
            let state = paused ? "Paused" : off ? "Mic off" : title(at: timeline.date)
            let color = off || paused ? AppTheme.disabledFill : active ? AppTheme.ink : controller.mic == .failed ? AppTheme.paper : AppTheme.sign
            let ink = active && !off && !paused ? AppTheme.paper : AppTheme.ink
            HStack(spacing: 9) {
                Group {
                    if controller.mic == .thinking, !off && !paused {
                        ProgressView().tint(ink)
                    } else {
                        Image(systemName: paused ? "pause.fill" : "mic.fill")
                            .font(.title2.weight(.heavy))
                    }
                }
                .frame(width: variant == .square ? 32 : 37, height: 37)
                .background(ink.opacity(0.10), in: Circle())
                if variant != .square || active {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(state).font(.subheadline.weight(.heavy))
                        if !off && !paused {
                            if [.listening, .answering].contains(controller.mic) {
                                waveform
                            } else if let subtitle {
                                Text(subtitle).font(.caption2.weight(.semibold))
                            }
                        }
                    }
                    .frame(maxWidth: variant == .square ? 116 : .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, variant == .square && !active ? 11 : 12)
            .frame(minHeight: variant == .dock ? 84 : 56)
            .foregroundStyle(ink)
            .background(color, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(AppTheme.ink, lineWidth: 2))
            .overlay(alignment: .bottomLeading) {
                if !off, let deadline = controller.answerDeadline {
                    GeometryReader { geometry in
                        Capsule().fill(AppTheme.sign)
                            .frame(width: geometry.size.width * max(0, min(1, deadline.timeIntervalSince(timeline.date) / 6)))
                    }
                    .frame(height: 3)
                    .padding(.horizontal, 7)
                    .padding(.bottom, 3)
                    .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !touchStarted else { return }
                    touchStarted = true
                    hold = Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        guard !Task.isCancelled, controller.mic == .ready || controller.mic == .failed else { return }
                        holding = true
                        controller.holdMic(answer: answer)
                    }
                }
                .onEnded { drag in
                    hold?.cancel()
                    hold = nil
                    touchStarted = false
                    if holding {
                        holding = false
                        controller.releaseMic()
                    } else if abs(drag.translation.width) < 32, abs(drag.translation.height) < 32 {
                        controller.tapMic(answer: answer)
                    }
                })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state)
            .accessibilityValue(subtitle ?? "")
            .accessibilityIdentifier(variant == .dock ? "workout.mic" : "workout.sheet.mic")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { controller.tapMic(answer: answer) }
            .allowsHitTesting(!off && !paused)
        }
        .onDisappear { hold?.cancel() }
    }

    private var active: Bool { [.opening, .listening, .answering, .thinking].contains(controller.mic) }

    private func title(at date: Date) -> String {
        switch controller.mic {
        case .ready: "Tap to talk"
        case .opening: "Starting mic…"
        case .listening: "Listening"
        case .answering: "Answer · \(max(1, Int(ceil(controller.answerDeadline?.timeIntervalSince(date) ?? 6)))) s"
        case .thinking:
            (controller.thinkingSince.map { date.timeIntervalSince($0) >= 4 } ?? false) ? "Still working…" : "Thinking"
        case .failed: "Try again"
        }
    }

    private var subtitle: String? {
        switch controller.mic {
        case .ready: "or hold it"
        case .thinking: "Tap to cancel"
        case .failed: "or tap Type"
        default: nil
        }
    }

    private var waveform: some View {
        HStack(spacing: 3) {
            ForEach(Array([0.25, 0.55, 1, 0.55, 0.85, 0.33, 0.63, 0.25, 0.49].enumerated()), id: \.offset) { _, factor in
                Capsule().fill(AppTheme.sign)
                    .frame(width: 3, height: max(3, 15 * factor * (0.3 + controller.level)))
            }
        }
        .frame(height: 16)
        .accessibilityHidden(true)
    }
}

@MainActor
func workoutIconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: symbol)
            .font(.body.weight(.heavy))
            .frame(width: 44, height: 44)
            .background(AppTheme.paper, in: Circle())
            .overlay(Circle().strokeBorder(AppTheme.ink, lineWidth: 2))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
}

func workoutTime(_ elapsed: TimeInterval) -> String {
    let seconds = Int(max(0, elapsed))
    return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

extension WorkoutMove {
    func workoutMark(for item: RoutineItem) -> AdherenceStatus? {
        if item.isComplete && sets.isEmpty { return .complete }
        if status(for: item) == .skipped { return .skipped }
        if doneSets.isEmpty { return nil }
        if status(for: item) == .completed, !doneSets.contains(where: { $0.isShort(for: item) }) { return .complete }
        return .partial
    }
}
