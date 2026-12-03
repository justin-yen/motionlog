import Foundation

enum AppTab: String, CaseIterable, Sendable {
    case today = "Today"
    case history = "History"
    case profile = "Profile"
}

@MainActor
final class AppModel: ObservableObject {
    enum AuthStep: Equatable {
        case phone
        case code(phone: String)
        case authenticated
    }

    @Published var authStep: AuthStep
    @Published var routine: Routine?
    /// Logs from the current month, newest first. Today reads today's logs from here.
    @Published var history: [ExerciseLog] = [] {
        didSet { refreshCurrentMonth() }
    }
    /// History data by month start: that month's logs (grouped by day) and the plans in force.
    @Published private(set) var historyMonths: [Date: HistoryMonth] = [:]
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var selectedTab: AppTab = .today
    @Published var isTabBarHidden = false
    @Published private(set) var workoutDraft: WorkoutDraft?
    @Published private(set) var savedWorkout: SavedWorkout?
    @Published var workoutToast: String?
    @Published var workoutError: String?
    @Published private(set) var isSavingWorkout = false

    let isMockMode: Bool
    private let repository: any PTRepository
    private let supabase: SupabaseClient?
    private let exerciseLogParser: any ExerciseLogParsingService
    private let authTestPhone: String?
    private let authTestCode: String?
    private var lastLoadedDay: Date?
    private var isRefreshingForDayChange = false
    private var savingWorkoutIDs: Set<UUID> = []
    private var lastWorkoutScanDay: String?
    private var injectedWorkoutStore: WorkoutStore?
    private var workoutStore: WorkoutStore? {
        if let injectedWorkoutStore { return injectedWorkoutStore }
        if isMockMode { return WorkoutStore(owner: "demo") }
        return KeychainStore.loadSession().map { WorkoutStore(owner: $0.userID.uuidString) }
    }

    init(configuration: AppConfiguration = .current) {
        isMockMode = configuration.useMockData
        authTestPhone = configuration.authTestPhone
        authTestCode = configuration.authTestCode
        if configuration.useMockData {
            repository = MockPTRepository(persistWorkouts: true)
            supabase = nil
            exerciseLogParser = LocalExerciseLogParsingService()
            authStep = .authenticated
        } else if let url = configuration.supabaseURL, let key = configuration.supabaseAnonKey {
            let client = SupabaseClient(baseURL: url, anonKey: key)
            repository = SupabasePTRepository(client: client)
            supabase = client
            exerciseLogParser = FallbackExerciseLogParsingService(
                primary: SupabaseExerciseLogParsingService(client: client),
                fallback: LocalExerciseLogParsingService()
            )
            authStep = KeychainStore.loadSession() == nil ? .phone : .authenticated
        } else {
            repository = MockPTRepository()
            supabase = nil
            exerciseLogParser = LocalExerciseLogParsingService()
            authStep = .phone
            errorMessage = "Supabase configuration is missing."
        }
    }

    init(repository: any PTRepository, workoutStore: WorkoutStore? = nil) {
        injectedWorkoutStore = workoutStore ?? WorkoutStore(owner: UUID().uuidString, base: FileManager.default.temporaryDirectory)
        isMockMode = true
        self.repository = repository
        supabase = nil
        exerciseLogParser = LocalExerciseLogParsingService()
        authTestPhone = nil
        authTestCode = nil
        authStep = .authenticated
    }

    func requestCode(phone: String) async {
        guard let supabase else {
            errorMessage = "Connect Supabase before requesting a real code."
            return
        }
        if phone == authTestPhone {
            errorMessage = nil
            authStep = .code(phone: phone)
            return
        }
        await perform {
            try await supabase.requestOTP(phone: phone)
            self.authStep = .code(phone: phone)
        }
    }

    func testCodeHint(for phone: String) -> String? {
        phone == authTestPhone ? authTestCode : nil
    }

    func verifyCode(_ code: String, phone: String) async {
        guard let supabase else { return }
        await perform {
            _ = try await supabase.verifyOTP(phone: phone, code: code)
            self.authStep = .authenticated
            await self.loadHome()
        }
    }

    func loadHome(at date: Date = .now) async {
        await restoreWorkouts(at: date)
        var didLoad = false
        await perform {
            let month = HistoryMonth.bounds(containing: date)
            async let routine = self.repository.todayRoutine()
            async let logs = self.repository.logs(from: month.start, to: month.end)
            async let plans = self.repository.plans(from: month.start, to: month.end)
            self.routine = try await routine
            // History can still fall back to the current plan if older plans fail to load.
            self.currentMonthPlans = (try? await plans) ?? []
            self.historyMonths = [:]
            self.history = try await logs
            didLoad = true
        }
        if didLoad { lastLoadedDay = Calendar.current.startOfDay(for: date) }
        if routine == nil, let workoutDraft { routine = workoutDraft.header.routine }
    }

    /// Refreshes data when an already-running app becomes active on a new local day.
    /// Same-day foreground transitions are intentionally ignored.
    func refreshForCurrentDayIfNeeded(at date: Date = .now) async {
        guard authStep == .authenticated else { return }
        let day = Calendar.current.startOfDay(for: date)
        guard lastLoadedDay != day, !isRefreshingForDayChange else { return }
        isRefreshingForDayChange = true
        defer { isRefreshingForDayChange = false }
        await loadHome(at: date)
    }

    /// Loads a past month for History the first time it's shown. The current month is kept up
    /// to date by loadHome and by saving logs and plans.
    func loadHistoryMonth(containing date: Date) async throws {
        let month = HistoryMonth.bounds(containing: date)
        guard historyMonths[month.start] == nil else { return }
        async let logs = repository.logs(from: month.start, to: month.end)
        async let plans = repository.plans(from: month.start, to: month.end)
        let loaded = HistoryMonth(start: month.start, logs: try await logs, plans: try await plans)
        try Task.checkCancellation()
        if historyMonths[month.start] == nil { historyMonths[month.start] = loaded }
    }

    /// History data for the month containing `date`, if it has loaded.
    func historyMonth(containing date: Date) -> HistoryMonth? {
        historyMonths[HistoryMonth.bounds(containing: date).start]
    }

    private var currentMonthPlans: [Routine] = []

    private func refreshCurrentMonth() {
        let month = HistoryMonth.bounds(containing: .now)
        historyMonths[month.start] = HistoryMonth(start: month.start, logs: history, plans: currentMonthPlans)
    }

    func save(_ draft: ExerciseLogDraft) async -> Bool {
        var didSave = false
        await perform {
            let saved = try await self.repository.saveLog(draft)
            self.history.insert(saved, at: 0)
            if let itemID = draft.routineItemID,
               let itemIndex = self.routine?.routineItems.firstIndex(where: { $0.id == itemID }) {
                self.routine?.routineItems[itemIndex].isComplete = true
            }
            didSave = true
        }
        return didSave
    }

    func beginWorkout(at date: Date = .now) -> Bool {
        if workoutDraft != nil { return true }
        guard let routine, let store = workoutStore else { return false }
        var snapshot = routine
        snapshot.routineItems = routine.routineItems.sorted { $0.position < $1.position }.map { item in
            var item = item
            item.isComplete = isDone(item)
            return item
        }
        guard let first = snapshot.routineItems.first(where: { !$0.isComplete }) else { return false }
        do {
            workoutDraft = try store.start(routine: snapshot, first: first, at: date)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func recordWorkoutEvent(_ event: WorkoutEvent, at date: Date = .now) -> Bool {
        guard let store = workoutStore, var draft = workoutDraft, draft.saveRequest == nil else { return false }
        do {
            try store.append(event, to: &draft, at: date)
            workoutDraft = draft
            return true
        } catch {
            workoutError = "Couldn’t save this action on your phone. \(error.localizedDescription)"
            return false
        }
    }

    func workoutAudioURL(_ id: UUID) -> URL? {
        guard let draft = workoutDraft else { return nil }
        return workoutStore?.audioURL(id, in: draft.id)
    }

    var hostedWorkoutInterpreter: WorkoutInterpreter.HostedInterpretation? {
        guard let supabase else { return nil }
        return { request in
            let data = try await supabase.invokeFunction("interpret-session-command", body: request, timeout: 13)
            let result = try JSONDecoder().decode(WorkoutInterpretation.self, from: data)
            guard result.version == 2 else { throw ClientError.invalidResponse }
            return result
        }
    }

    var hostedSafetyAnswer: WorkoutSafetyAnswer.Classifier? {
        guard let supabase else { return nil }
        return { request in
            let data = try await supabase.invokeFunction("interpret-session-command", body: request, timeout: 13)
            return try JSONDecoder().decode(WorkoutSafetyAnswer.Response.self, from: data).intent
        }
    }

    func saveWorkout() async -> Bool {
        guard let store = workoutStore, var draft = workoutDraft, !savingWorkoutIDs.contains(draft.id) else { return false }
        workoutError = nil
        isSavingWorkout = true
        defer { isSavingWorkout = false }
        do {
            if draft.saveRequest == nil {
                try store.append(.saveRequested(.user), to: &draft)
                workoutDraft = draft
            }
            let summary = try await persistWorkout(draft, store: store)
            if workoutDraft?.id == draft.id { workoutDraft = nil }
            savedWorkout = summary
            workoutToast = "Saved to History · \(summary.sets) \(summary.sets == 1 ? "set" : "sets")"
            return true
        } catch {
            workoutError = "Couldn’t save to History. Your workout is still on this phone. \(error.localizedDescription)"
            return false
        }
    }

    func discardWorkout() -> Bool {
        guard let store = workoutStore, let draft = workoutDraft, draft.saveRequest == nil else { return false }
        do {
            try store.discard(draft.id)
            workoutDraft = nil
            workoutError = nil
            return true
        } catch {
            workoutError = error.localizedDescription
            return false
        }
    }

    private func restoreWorkouts(at date: Date) async {
        guard let store = workoutStore else { return }
        let day = LocalDateKey.string(for: date)
        guard lastWorkoutScanDay != day else { return }
        lastWorkoutScanDay = day
        do {
            savedWorkout = try store.saved(on: day)
            let drafts = try store.drafts()
            if let live = workoutDraft, live.header.day != day { workoutDraft = nil }
            for var draft in drafts where draft.header.day < day {
                guard !savingWorkoutIDs.contains(draft.id) else { continue }
                do {
                    if draft.saveRequest == nil {
                        try store.append(.saveRequested(.auto), to: &draft, at: date)
                    }
                    _ = try await persistWorkout(draft, store: store)
                    let when = draft.header.startedAt.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
                    workoutToast = "Saved your unfinished workout from \(when) to History."
                } catch {
                    // An older draft stays on disk until the next launch or day change.
                    continue
                }
            }
            if let draft = drafts.last(where: { $0.header.day == day }), workoutDraft?.id != draft.id {
                var restored = draft
                if restored.saveRequest == nil {
                    let interruptedAt = restored.lastEventAt
                    if restored.phase == .active {
                        try store.append(.phase(.paused), to: &restored, at: interruptedAt)
                    }
                    for var capture in restored.captures.values where capture.disposition == .pending {
                        capture.disposition = .kept
                        try store.append(.capture(capture, receipt: nil), to: &restored, at: interruptedAt)
                    }
                }
                workoutDraft = restored
            } else if workoutDraft?.header.day != day {
                workoutDraft = nil
            }
        } catch {
            lastWorkoutScanDay = nil
            workoutError = error.localizedDescription
        }
    }

    private func persistWorkout(_ draft: WorkoutDraft, store: WorkoutStore) async throws -> SavedWorkout {
        guard let (end, date) = draft.saveRequest, savingWorkoutIDs.insert(draft.id).inserted else {
            throw ClientError.invalidResponse
        }
        defer { savingWorkoutIDs.remove(draft.id) }
        let payload = WorkoutSave(draft: draft, end: end, completedAt: date, store: store)
        let logs = try await repository.saveWorkout(payload)
        let summary = SavedWorkout(draft: draft, completedAt: date)
        try store.markSaved(summary)
        let month = HistoryMonth.bounds(containing: .now)
        history = (history.filter { $0.sessionID != draft.id } + logs.filter { month.start <= $0.performedAt && $0.performedAt < month.end })
            .sorted { $0.performedAt > $1.performedAt }
        let logsByMonth = Dictionary(grouping: logs) { HistoryMonth.bounds(containing: $0.performedAt).start }
        for (start, monthLogs) in logsByMonth where start != month.start {
            if let cached = historyMonths[start] {
                historyMonths[start] = cached.replacingWorkout(draft.id, with: monthLogs)
            }
        }
        return summary
    }

    func parseVoiceLog(transcript: String, item: RoutineItem) async -> VoiceLogExtraction {
        do {
            return try await exerciseLogParser.parse(transcript: transcript, item: item)
        } catch {
            return VoiceLogParser.parse(transcript)
        }
    }

    func moveRoutineItems(from source: IndexSet, to destination: Int) async {
        guard var routine else { return }
        routine.routineItems.move(fromOffsets: source, toOffset: destination)
        for index in routine.routineItems.indices { routine.routineItems[index].position = index }
        self.routine = routine
        do {
            try await repository.reorder(routineID: routine.id, itemIDs: routine.routineItems.map(\.id))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func moveRoutineItem(_ draggedID: UUID, before targetID: UUID) async {
        guard var routine,
              draggedID != targetID,
              let source = routine.routineItems.firstIndex(where: { $0.id == draggedID }),
              let target = routine.routineItems.firstIndex(where: { $0.id == targetID }) else { return }
        let item = routine.routineItems.remove(at: source)
        let adjustedTarget = source < target ? target - 1 : target
        routine.routineItems.insert(item, at: adjustedTarget)
        for index in routine.routineItems.indices { routine.routineItems[index].position = index }
        self.routine = routine
        do {
            try await repository.reorder(routineID: routine.id, itemIDs: routine.routineItems.map(\.id))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Use the plan in force on the day. Today's plan can fill in while the current month loads.
    func plan(for date: Date) -> Routine? {
        if let month = historyMonth(containing: date), !month.plans.isEmpty { return month.plan(for: date) }
        guard Calendar.current.isDate(date, equalTo: .now, toGranularity: .month), let routine else { return nil }
        return [routine].plan(for: date)
    }

    /// Exercises the user already has, for the add-a-move picker. Empty if they can't be loaded.
    func exerciseLibrary() async -> [Exercise] {
        (try? await repository.exercises()) ?? []
    }

    /// Saves the plan edited on Today. Returns false and shows the error if saving failed,
    /// so the user stays in edit mode with their changes.
    func saveRoutine(_ draft: RoutineEditDraft) async -> Bool {
        var didSave = false
        await perform {
            self.routine = try await self.repository.saveRoutine(draft.update())
            didSave = true
            let month = HistoryMonth.bounds(containing: .now)
            self.currentMonthPlans = (try? await self.repository.plans(from: month.start, to: month.end)) ?? self.currentMonthPlans
            self.refreshCurrentMonth()
        }
        return didSave
    }

    /// Every log for this exercise made today, newest first.
    func todayLogs(for item: RoutineItem) -> [ExerciseLog] {
        history
            .filter { $0.matches(item) && Calendar.current.isDateInToday($0.performedAt) }
            .sorted { $0.performedAt > $1.performedAt }
    }

    /// The most recent log remains the compact result shown on the Today routine row.
    func todayLog(for item: RoutineItem) -> ExerciseLog? {
        todayLogs(for: item).first
    }

    /// Done if the routine says so or there is a log for it today.
    func isDone(_ item: RoutineItem) -> Bool {
        item.isComplete || todayLogs(for: item).contains {
            $0.sessionID == nil || $0.status == .skipped || ($0.setsCompleted ?? 0) > 0
        }
    }

    func signOut() async {
        await supabase?.signOut()
        resetWorkoutState()
        routine = nil
        history = []
        selectedTab = .today
        authStep = .phone
    }

    private func resetWorkoutState() {
        workoutDraft = nil
        savedWorkout = nil
        workoutToast = nil
        workoutError = nil
        lastWorkoutScanDay = nil
        lastLoadedDay = nil
    }

    private func perform(_ operation: () async throws -> Void) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            try await operation()
        } catch ClientError.sessionExpired {
            await supabase?.signOut()
            resetWorkoutState()
            routine = nil
            history = []
            authStep = .phone
            errorMessage = ClientError.sessionExpired.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
