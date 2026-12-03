import Foundation

enum WorkoutIntent: String, Codable, Sendable {
    case logSets = "log_sets"
    case amend, skip, navigate, query, control, symptom, undo, unclear
}

enum WorkoutCommandOperation: String, Codable, Sendable {
    case current, next, previous, left, start, pause, resume, finish, cancel
    case whole, remaining, last, currentSet, confirmedTimedSet = "confirmed_timed_set"
}

struct WorkoutCommandSet: Codable, Equatable, Sendable {
    var index: Int?
    var values = WorkoutValues()
}

struct WorkoutCommand: Codable, Equatable, Sendable {
    let intent: WorkoutIntent
    var itemID: UUID?
    var operation: WorkoutCommandOperation?
    var count: Int?
    var defaults: WorkoutValues?
    var sets: [WorkoutCommandSet]?
    var carryBand: Bool?
    var carryWeight: Bool?
    var symptom: String?
    var redFlag: Bool?
}

struct WorkoutOption: Codable, Equatable, Sendable, Identifiable {
    let label: String
    let commands: [WorkoutCommand]
    var id: String { label }
}

struct WorkoutClarification: Codable, Equatable, Sendable {
    let question: String
    let options: [WorkoutOption]
}

struct WorkoutInterpretation: Codable, Equatable, Sendable {
    let version: Int
    var commands: [WorkoutCommand]
    var clarification: WorkoutClarification?

    init(_ commands: [WorkoutCommand], clarification: WorkoutClarification? = nil) {
        version = 2
        self.commands = commands
        self.clarification = clarification
    }
}

struct WorkoutInterpretationRequest: Encodable, Sendable {
    struct Move: Encodable, Sendable {
        let id: UUID
        let name: String
        let trackingMode: TrackingMode
        let slots: Int
    }

    let version = 2
    let fillsPrescriptionForSetCount = true
    let transcript: String
    let moves: [Move]
    let currentItemID: UUID
    let currentSet: Int
    let lastItemID: UUID?
    let lastSetIndexes: [Int]

    init(transcript: String, draft: WorkoutDraft, focusedItemID: UUID?) {
        let active = draft.items.first { $0.id == focusedItemID } ?? draft.current
        self.transcript = transcript
        moves = draft.items.map {
            Move(id: $0.id, name: $0.exercise.name, trackingMode: $0.workoutMode, slots: $0.workoutSetCount)
        }
        currentItemID = active.id
        currentSet = draft.move(active).nextSet(for: active)
        lastItemID = draft.lastAction?.itemID
        lastSetIndexes = draft.lastAction?.indexes ?? []
    }
}

enum WorkoutResolution: Equatable, Sendable {
    case resolved(WorkoutInterpretation)
    case retained(symptom: WorkoutCommand?)
}

enum WorkoutSafetyAnswer: String, Codable, Sendable {
    case continueWorkout = "continue"
    case endWorkout = "end"
    case unclear

    struct Request: Encodable, Sendable {
        let mode = "safety_answer"
        let transcript: String
    }

    struct Response: Decodable {
        let intent: WorkoutSafetyAnswer
    }

    typealias Classifier = @Sendable (Request) async throws -> WorkoutSafetyAnswer

    static func resolve(_ transcript: String, hosted: Classifier?) async -> Self {
        let text = WorkoutInterpreter.normalized(transcript)
        // A safety answer never turns a new report of a red flag into a decision to continue.
        guard WorkoutInterpreter.symptom(in: transcript)?.redFlag != true else { return .unclear }
        switch text {
        case "keep going", "continue": return .continueWorkout
        case "end", "end workout", "end the workout": return .endWorkout
        default: break
        }
        guard let hosted, isRelevant(text) else { return .unclear }
        return (try? await hosted(Request(transcript: transcript))) ?? .unclear
    }

    // Keep this screen's relevance check aligned with the Edge Function's safety-answer mode.
    private static func isRelevant(_ text: String) -> Bool {
        let decision = #"\b(?:continue|resume|stop|end|finish|keep (?:going|moving|exercising)|carry on|move on|go on|push through|do (?:one|1|another)|take (?:a break|a rest)|call it a day|wrap it up|done|enough)\b"#
        let workout = #"\b(?:workout|exercis(?:e|es|ing)|routine|session|next move|another set|next set)\b"#
        let shortReply = #"^(?:(?:yes|yeah|no|nah|okay|ok|sure|please|actually|i think|i guess|i (?:want|need|would like) to|id like to|lets|im going to|im ready to|we can|can we|i can|i should|maybe|probably|not sure (?:if|whether) i should|i dont want to) )*(?:carry on|move on|go on|keep (?:going|moving)|push through|continue|resume|stop|end|finish|wrap it up|call it a day|thats enough|im done|i think im done|ive had enough|take a break|do another)(?: (?:now|please|for (?:today|now)|here|thanks|thank you|a little longer|or stop|or continue|or end))?$"#
        let answerOnly = #"^(?:yes|yeah|no|nah|im not sure|i dont know|maybe)$"#
        return text.range(of: shortReply, options: .regularExpression) != nil
            || text.range(of: answerOnly, options: .regularExpression) != nil
            || (text.range(of: decision, options: .regularExpression) != nil
                && text.range(of: workout, options: .regularExpression) != nil)
    }
}

enum WorkoutInterpreter {
    typealias HostedInterpretation = @Sendable (WorkoutInterpretationRequest) async throws -> WorkoutInterpretation

    static func resolve(_ transcript: String, in draft: WorkoutDraft, focusedItemID: UUID? = nil,
                        hosted: HostedInterpretation?) async -> WorkoutResolution {
        let local = local(transcript, in: draft, focusedItemID: focusedItemID)
        let evidence = local?.commands.first { $0.intent == .symptom } ?? symptom(in: transcript)
        let incompleteWork = evidence.map {
            let preceding = normalized(originalBeforeSymptom(transcript, symptom: $0.symptom))
            return matches(preceding, #"^\s*(?:i (?:did|got|managed|made|completed|finished|knocked out|squeezed in)|did|managed|completed|finished)\b"#)
                && local?.commands.contains(where: { $0.intent == .logSets || $0.intent == .amend }) != true
        } ?? false
        if let local, local.clarification != nil ||
            (!incompleteWork && !local.commands.contains(where: { $0.intent == .unclear })) {
            return .resolved(local)
        }

        // Keep unrelated microphone input out of the hosted path. Known emergency wording is handled locally.
        let text = normalized(transcript)
        let refersToWorkout = evidence != nil || incompleteWork || matches(text, workoutTerms)
            || !matchingItems(in: text, items: draft.items).isEmpty
        guard refersToWorkout, evidence?.redFlag != true, !declinedWork(text), let hosted else {
            return .retained(symptom: evidence)
        }
        let request = WorkoutInterpretationRequest(transcript: transcript, draft: draft, focusedItemID: focusedItemID)
        guard let result = try? await hosted(request), result.version == 2 else {
            return .retained(symptom: evidence)
        }
        if result.clarification != nil { return .resolved(result) }
        let useful = result.commands.contains { $0.intent != .unclear }
        let resolvedWork = !incompleteWork || result.commands.contains { $0.intent == .logSets || $0.intent == .amend }
        return useful && resolvedWork ? .resolved(result) : .retained(symptom: evidence)
    }

    private static func declinedWork(_ input: String) -> Bool {
        matches(input, #"^(?:what if|should i|can i|could i|i might|i may|i will|i plan to)\b|^(?:(?:ill|i (?:need|have|want) to) (?:do|perform|finish|complete)|there (?:are|were))\b(?=.*\b(?:sets?|rounds?|reps?)\b)|\b(?:dont|do not|didnt|did not|never) (?:log|record|do|finish|complete)\b"#)
    }

    private static let workoutTerms = #"\b(?:workout|exercises?|routine|reps?|repetitions?|sets?|rounds?|band|weights?|pounds?|lbs?|kilos?|kilograms?|kgs?|seconds?|secs?|minutes?|pain|skip|paused?|resume|hold|held|stretch|warmup|cooldown|dozen)\b"#

    static func local(_ transcript: String, in draft: WorkoutDraft, focusedItemID: UUID? = nil) -> WorkoutInterpretation? {
        let input = normalized(transcript)
        guard !input.isEmpty else { return nil }
        if declinedWork(input) {
            return symptom(in: transcript).map { WorkoutInterpretation([$0]) }
        }
        if let compound = compoundCommands(in: transcript, draft: draft, focusedItemID: focusedItemID) {
            return compound
        }
        let current = draft.items.first { $0.id == focusedItemID } ?? draft.current
        let candidates = matchingItems(in: input, items: draft.items)
        let target = candidates.count == 1 ? candidates.first : nil
        let item = target ?? current
        let safety = symptom(in: transcript)
        let main = safety.map { originalBeforeSymptom(transcript, symptom: $0.symptom) } ?? transcript
        let words = normalized(main)
        var commands: [WorkoutCommand] = []

        if matches(input, #"^(?:undo(?: that| last (?:set|action))?|(?:oh )?never mind)$"#) {
            return WorkoutInterpretation([WorkoutCommand(intent: .undo)])
        }
        let control: [(String, WorkoutCommandOperation)] = [
            (#"^(?:start(?: my| the)? (?:routine|workout)|start workout)$"#, .start),
            (#"^(?:pause(?: the workout)?|take a break)$"#, .pause),
            (#"^(?:resume(?: the workout)?|keep going|continue)$"#, .resume),
            (#"^(?:(?:stop|end|finish)(?: the workout| session| workout)?|(?:skip|stop) the rest of (?:the |my )?workout)$"#, .finish),
            (#"^(?:cancel|discard)(?: the workout| workout| session)?$"#, .cancel)
        ]
        if let candidate = control.first(where: { matches(input, $0.0) }) {
            return WorkoutInterpretation([WorkoutCommand(intent: .control, operation: candidate.1)])
        }
        let queries: [(String, WorkoutCommandOperation)] = [
            (#"^(?:what do i have left|what(?:s| is) left|which moves are left|how many (?:are )?left)$"#, .left),
            (#"^(?:what(?:s| is) next|what do i do next)$"#, .next),
            (#"^(?:what am i doing|what(?:s| is) (?:this|the current move)|what exercise is this)$"#, .current)
        ]
        if let candidate = queries.first(where: { matches(input, $0.0) }) {
            return WorkoutInterpretation([WorkoutCommand(intent: .query, operation: candidate.1)])
        }
        if input == "next" || input == "next move" { return WorkoutInterpretation([WorkoutCommand(intent: .navigate, operation: .next)]) }
        if ["previous", "previous move", "go back", "back"].contains(input) {
            return WorkoutInterpretation([WorkoutCommand(intent: .navigate, operation: .previous)])
        }

        let isAmend = matches(words, #"^(?:actually|no\b|i meant|it was|change|correct|make that|fix)\b"#)
        let isSkip = matches(words, #"\bskip\b"#)
        let base = words.components(separatedBy: " skip ").first ?? words
        let lastItem = draft.items.first { $0.id == draft.lastAction?.itemID }
        let parsingItem = isAmend ? target ?? lastItem ?? item : item
        let parsed = parseSets(base, original: main, item: parsingItem, isAmend: isAmend)
        if var parsed {
            parsed.itemID = isAmend ? target?.id : item.id
            commands.append(parsed)
        }

        if isSkip {
            let remaining = matches(words, #"\b(?:the rest|remaining|other sets)\b"#)
            if remaining || matches(words, #"^(?:please )?skip (?:this|it|this (?:one|1)|this move|the current move)$"#) || !candidates.isEmpty {
                commands.append(WorkoutCommand(intent: .skip, itemID: item.id, operation: remaining ? .remaining : .whole))
            } else {
                return nil
            }
        } else if parsed == nil, !candidates.isEmpty, !isAmend, isNavigation(words, candidates: candidates) {
            commands.append(WorkoutCommand(intent: .navigate, itemID: item.id))
        }

        if let safety {
            // A pain rating without a set is handled independently of the active exercise's values.
            if let rating = safety.defaults?.pain, rating < 5, commands.isEmpty { return nil }
            var symptom = safety
            symptom.itemID = isAmend ? target?.id ?? lastItem?.id ?? item.id : item.id
            commands.append(symptom)
        }

        guard !commands.isEmpty else { return nil }
        if candidates.count == 2, commands.contains(where: { [.logSets, .amend, .skip, .navigate].contains($0.intent) }) {
            let options = candidates.map { candidate in
                let resolved = commands.map { command in
                    var command = command
                    command.itemID = candidate.id
                    return command
                }
                return WorkoutOption(label: optionLabel(candidate.exercise.name), commands: resolved)
            }
            let wallSlides = candidates.allSatisfy { normalized($0.exercise.name).contains("wall slide") }
            return WorkoutInterpretation([], clarification: WorkoutClarification(
                question: wallSlides ? "Which wall slide?" : "Which exercise?", options: options
            ))
        }
        if candidates.count > 2 { return nil }

        if let alternate = group(#"\b(?:maybe|or)\s+(\d+)\b"#, in: words),
           let value = Int(alternate),
           let original = commands.first(where: { $0.intent == .logSets || $0.intent == .amend }),
           let originalQuantity = original.defaults?.quantity, originalQuantity != value {
            var alternative = original
            if item.workoutMode == .duration { alternative.defaults?.durationSeconds = value }
            else { alternative.defaults?.reps = value }
            let alternatives = commands.map { $0 == original ? alternative : $0 }
            return WorkoutInterpretation([], clarification: WorkoutClarification(
                question: "Which value did you do?",
                options: [WorkoutOption(label: "\(originalQuantity)", commands: commands),
                          WorkoutOption(label: "\(value)", commands: alternatives)]
            ))
        }
        return WorkoutInterpretation(commands)
    }

    private static func compoundCommands(in transcript: String, draft: WorkoutDraft, focusedItemID: UUID?) -> WorkoutInterpretation? {
        guard let separator = try? NSRegularExpression(
            pattern: #"\b(?:and then|and also|then|and)\s+(?=(?:change|correct|skip|log|set\s+(?:\d+|one|two|three))\b)"#,
            options: .caseInsensitive
        ) else { return nil }
        var parts = transcript.components(separatedBy: separator)
        guard parts.count > 1 else { return nil }
        if matches(normalized(parts[0]), #"^(?:change|correct)\b"#) {
            parts = parts.map { part in normalized(part).hasPrefix("set ") ? "Change " + part : part }
        }
        let parsed = parts.compactMap { local($0, in: draft, focusedItemID: focusedItemID) }
        guard parsed.count == parts.count, parsed.allSatisfy({ $0.clarification == nil }) else {
            return WorkoutInterpretation([WorkoutCommand(intent: .unclear)])
        }
        return WorkoutInterpretation(parsed.flatMap(\.commands))
    }

    static func matchingItems(in text: String, items: [RoutineItem]) -> [RoutineItem] {
        let input = normalized(text)
        let scores: [(RoutineItem, Int)] = items.compactMap { item in
            let aliases = aliases(for: item.exercise.name)
            let exact = aliases.filter { containsPhrase($0, in: input) }
            if let longest = exact.max(by: { $0.count < $1.count }) { return (item, longest.count + 10) }
            guard input.split(separator: " ").count <= 9 else { return nil }
            let utterance = input.replacingOccurrences(of: #"^(?:(?:next|do|go back to|lets do|switch to|start|take me to)(?: the)? )+"#,
                                                        with: "", options: .regularExpression)
            if aliases.contains(where: { $0.count >= 5 && editDistanceAtMostOne(utterance, $0) }) { return (item, 1) }
            return nil
        }
        guard let best = scores.map(\.1).max() else { return [] }
        return scores.filter { $0.1 == best }.map(\.0)
    }

    static func numericPain(in transcript: String) -> Int? {
        group(painPattern, in: normalized(transcript)).flatMap(Int.init)
    }

    private static let painPattern = #"\bpain(?:\s+(?:is|was|level|at|of|its|it is|went to|after))?(?:\s+a)?\s+(\d+)\b"#

    static func symptom(in transcript: String) -> WorkoutCommand? {
        let red = #"\b(?:chest pain|dizz(?:y|iness)|lightheaded|short(?:ness)? of breath|trouble breathing|can(?:not|'t|’t) breathe|(?:numbness|tingling)(?:\s+\w+){0,5}\s+(?:spread(?:s|ing)?|travel(?:s|ing)?|down|up)|(?:spreading|traveling) (?:numbness|tingling)|i (?:just )?(?:fell|fallen)|(?:had|took) a fall)\b"#
        let marker = #"\b(?:pinch(?:y|ing|es)|sharp pain|shooting pain|burning|numb(?:ness)?|tingl(?:ing|es)|swoll(?:en|ing)|swell(?:ing|s)|hurt(?:s|ing)?|ach(?:e|es|ing)|throbbing|cramp(?:ed|s|ing)?|spasm(?:s)?|painful|pain (?:got|getting|is getting|is) worse)\b"#
        let pain = painPattern
        let clauses = transcript.components(separatedBy: try! NSRegularExpression(pattern: #"[.!?;—\n]+|,\s*|\s+-\s+"#))
        for pattern in [red, marker, pain] {
            for clause in clauses {
                let candidate = clause.trimmingCharacters(in: .whitespacesAndNewlines)
                let tested = pattern == pain ? normalized(candidate) : candidate
                guard let range = tested.range(of: pattern, options: [.caseInsensitive, .regularExpression]) else { continue }
                let prefix = String(tested[..<range.lowerBound])
                if matches(prefix.lowercased(), #"\b(?:no|not|never|without|dont|don.t|isnt|isn.t)\b(?:\s+\w+){0,4}\s*$"#) { continue }
                if pattern == pain {
                    guard let rating = group(pain, in: tested).flatMap(Int.init), (5...10).contains(rating) else { continue }
                    return WorkoutCommand(intent: .symptom, defaults: WorkoutValues(pain: rating),
                                          symptom: painPhrase(in: candidate) ?? candidate, redFlag: false)
                }
                let symptomText = candidate.replacingOccurrences(
                    of: #"^.*?(?=\b(?:my|i(?:['’]m)?|the|it)\s+[^.!?]*(?:pinch|pain|dizz|hurt|numb|tingl|breath|fell|fall|burn|swell|swoll|ach|cramp|spasm))"#,
                    with: "", options: [.regularExpression, .caseInsensitive]
                )
                return WorkoutCommand(intent: .symptom, symptom: symptomText, redFlag: pattern == red)
            }
        }
        return nil
    }

    private static func painPhrase(in text: String) -> String? {
        guard let range = text.range(of: #"\bpain\b.*$"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(text[range])
    }

    private static func originalBeforeSymptom(_ transcript: String, symptom: String?) -> String {
        guard let symptom, let range = transcript.range(of: symptom), !range.isEmpty else { return transcript }
        // A numeric pain rating can be part of the set as well as a safety trigger.
        if matches(normalized(symptom), #"^pain(?:\s+\w+){0,3}\s+\d+"#) { return transcript }
        return String(transcript[..<range.lowerBound])
    }

    private static func parseSets(_ words: String, original: String, item: RoutineItem, isAmend: Bool) -> WorkoutCommand? {
        let overridePattern = #"\b(?:the )?(?:(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|last)(?: (?:set|one))?|set (\d+)) (?:was |were |with |only |at |had |i did |i felt )+"#
        let ranges = regex(overridePattern, in: words)
        let overrideRanges = isAmend ? [] : ranges.filter { match in
            let prefix = String(words[..<match.range.lowerBound])
            return matches(prefix, #"\b\d+ (?:sets|rounds|more|each)\b"#)
        }
        let base = overrideRanges.first.map { String(words[..<$0.range.lowerBound]) } ?? words
        let count = group(#"\b(\d+) (?:more )?(?:sets?|rounds?)\b"#, in: base).flatMap(Int.init)
            ?? group(#"\b(\d+) more\b"#, in: base).flatMap(Int.init)
        let confirmedTimedSet = item.workoutMode == .duration && matches(base, #"^(?:thats|that is|there(?:s| is)|i finished|i completed|done with) (?:1|one)(?: set)?$"#)
        var defaults = readValues(base, original: original, mode: item.workoutMode, isAmend: isAmend)
        var overrides: [WorkoutCommandSet] = []
        for (offset, match) in overrideRanges.enumerated() {
            let index = match.groups[0].flatMap { ordinals[$0] } ?? match.groups[1].flatMap(Int.init)
            let end = offset + 1 < overrideRanges.count ? overrideRanges[offset + 1].range.lowerBound : words.endIndex
            guard let index else { continue }
            let segment = String(words[match.range.upperBound..<end])
                .replacingOccurrences(of: #"\b(?:and|but|then|also)\s*$"#, with: "", options: .regularExpression)
            let patch = readValues(segment, original: original, mode: item.workoutMode, isAmend: true)
            if patch.note != nil { defaults.note = nil }
            overrides.append(WorkoutCommandSet(index: index, values: patch))
        }
        let carryBand = containsPhrase("same band", in: words)
        let carryWeight = containsPhrase("same weight", in: words)
        let confirmsCount = count != nil && (
            matches(base, #"^(?:(?:i|we|ive|weve) )?(?:just )?(?:did|done|completed|finished|performed|got|managed|knocked out|logged)\b"#)
            || matches(base, #"^\d+ (?:more )?(?:sets?|rounds?|more)(?: (?:done|completed|finished|today))?$"#)
            || defaults.resistance != nil || !overrides.isEmpty
        )
        if isAmend {
            guard defaults != WorkoutValues() || carryBand || carryWeight else { return nil }
            let index = group(#"\bset (\d+)\b"#, in: words).flatMap(Int.init)
                ?? group(#"\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth) set\b"#, in: words).flatMap { ordinals[$0] }
            let last = matches(words, #"\blast(?: set| one)?\b"#)
            return WorkoutCommand(intent: .amend, operation: last ? .last : nil, defaults: defaults,
                                  sets: index.map { [WorkoutCommandSet(index: $0)] },
                                  carryBand: carryBand, carryWeight: carryWeight)
        }
        guard defaults.quantity != nil || confirmsCount || confirmedTimedSet else { return nil }
        return WorkoutCommand(intent: .logSets, operation: confirmedTimedSet ? .confirmedTimedSet : nil,
                              count: count, defaults: defaults, sets: overrides, carryBand: carryBand, carryWeight: carryWeight)
    }

    private static func readValues(_ words: String, original: String, mode: TrackingMode, isAmend: Bool) -> WorkoutValues {
        var result = WorkoutValues()
        let reading = words.replacingOccurrences(of: #"\b\d+ (?:more )?(?:sets?|rounds?)\b|\bset \d+\b|\b\d+ more\b"#, with: " ", options: .regularExpression)
        result.reps = group(#"\b(\d+) (?:rep(?:s|etitions?)?|each(?: side)?)\b"#, in: reading).flatMap(Int.init)
        if let time = regex(#"\b(\d+)\s*(seconds?|secs?|s|minutes?|mins?|min)\b"#, in: reading).first,
           let number = time.groups[0].flatMap(Int.init), number <= Int(Int32.max) / 60 {
            let seconds = time.groups[1]?.hasPrefix("min") == true ? number * 60 : number
            let remainder = group(#"^\s*(?:and )?(\d+)\s*(?:seconds?|secs?|s)\b"#,
                                  in: String(reading[time.range.upperBound...])).flatMap(Int.init) ?? 0
            if remainder < 60 { result.durationSeconds = seconds + remainder }
        }
        if let weight = regex(#"\b(\d+(?:\.\d+)?)\s*(pounds?|lbs?|kilograms?|kilos?|kgs?)\b"#, in: reading).first {
            result.weightValue = weight.groups[0].flatMap(Double.init)
            result.weightUnit = weight.groups[1]?.hasPrefix("k") == true ? .kg : .lb
        }
        if let band = group(#"\b(red|green|yellow|blue|black|purple|orange|pink|gray|grey|silver|gold|light|medium|heavy)\s+(?:resistance )?band\b"#, in: reading) {
            result.bandResistance = "\(band.capitalized) band"
        }
        result.pain = numericPain(in: reading)
        if result.pain == nil,
           matches(original.lowercased(), #"\bpain (?:is|was|at) (?:too|to)(?=\s*(?:[,.;!?]|$)|\s+out of)"#) {
            result.pain = 2
        }
        if matches(reading, #"\b(?:pain free|no pain|without pain)\b"#) { result.pain = 0 }
        if matches(reading, #"\b(?:each|both) sides?\b|\bper side\b"#) { result.eachSide = true }
        if result.quantity == nil {
            let implied = group(#"\b\d+ (?:sets?|rounds?) of (\d+)\b(?!\s*(?:\.\d|lbs?\b|kgs?\b|pounds?\b|kilos?\b|kilograms?\b))"#, in: words)
                ?? group(#"^(?:i (?:did|got) |did |got |only )?(\d+)(?:$|\s+(?:red band|green band|pain|each side|on each side|well|or|maybe)\b)"#, in: reading.trimmingCharacters(in: .whitespaces))
                ?? group(#"\b(?:did|got) (\d+)\b(?! (?:lb|kg|pounds?|sets?|more))"#, in: reading)
                ?? (isAmend ? group(#"\b(?:to|was|were|meant|only|actually|no)\s+(\d+)\b(?!\s*(?:lb|kg|pounds?))"#, in: reading) : nil)
                ?? (isAmend ? group(#"^\s*(\d+)\s*$"#, in: reading) : nil)
                ?? group(#"\b(\d+) (?:a side|per side)\b"#, in: reading)
            if let number = implied.flatMap(Int.init) {
                if mode == .duration { result.durationSeconds = number }
                else { result.reps = number }
            }
        }
        result.note = note(in: original, segment: words)
        return result
    }

    private static func note(in original: String, segment: String) -> String? {
        let markers = #"\b(?:felt (?:it|more|better|easier|harder|fine|good|smooth|steady|different)|note(?: that)?[: ]|my form|form felt|on the left side it|on the right side it)\b[^.!?;—]*[.!?]?"#
        let marked = regex("(?i)" + markers, in: original)
        var notes = marked.map { String(original[$0.range]) }.filter {
            segment.contains(normalized($0)) && symptom(in: $0) == nil
        }
        let clauses = regex(#"[^.!?;—\n]+[.!?;]?"#, in: original).dropFirst()
        for clause in clauses {
            let text = String(original[clause.range]).trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedText = normalized(text)
            guard normalizedText.split(separator: " ").count >= 2, segment.contains(normalizedText),
                  !notes.contains(where: { normalized($0).contains(normalizedText) || normalizedText.contains(normalized($0)) }),
                  !matches(normalizedText, #"\b(?:\d+|reps?|sets?|seconds?|minutes?|band|weight|pain|skip|stop|same|each|first|second|third|last)\b"#),
                  symptom(in: text) == nil else { continue }
            notes.append(text)
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private static func aliases(for name: String) -> Set<String> {
        let name = normalized(name)
        var aliases: Set<String> = [name]
        if name.contains("wall slide") {
            aliases.formUnion(["wall slide", "wall slides"])
            if containsPhrase("facing wall", in: name) || containsPhrase("facing the wall", in: name) {
                aliases.formUnion(["facing wall", "facing the wall", "wall slide facing wall", "wall facing wall slide"])
            }
            if containsPhrase("facing forward", in: name) || containsPhrase("forward wall slide", in: name) {
                aliases.formUnion(["facing forward", "forward wall slide", "wall slide facing forward"])
            }
        }
        if name.contains("side plank") { aliases.formUnion(["side plank", "side planks", "plank", "planks"]) }
        if name.contains("row") { aliases.formUnion(["row", "rows", "dumbbell row", "dumbbell rows"]) }
        if name.contains("rotation") { aliases.formUnion(["rotation", "rotations", "band rotations", "external rotation"]) }
        let parts = name.split(separator: " ")
        if parts.count >= 2 { aliases.insert(parts.suffix(2).joined(separator: " ")) }
        if parts.count == 1 { aliases.insert(name + "s") }
        return aliases
    }

    private static func optionLabel(_ name: String) -> String {
        let text = normalized(name)
        if text.contains("wall slide") {
            if text.contains("facing forward") || text.contains("forward wall slide") { return "Facing forward" }
            if text.contains("facing wall") || text.contains("facing the wall") { return "Facing wall" }
        }
        return name
    }

    private static func isNavigation(_ text: String, candidates: [RoutineItem]) -> Bool {
        if matches(text, #"^(?:next|lets|do|go|switch|start|take me|move to)\b"#) { return true }
        return candidates.contains { aliases(for: $0.exercise.name).contains(text) }
    }

    private static func editDistanceAtMostOne(_ left: String, _ right: String) -> Bool {
        let a = Array(left), b = Array(right)
        guard abs(a.count - b.count) <= 1 else { return false }
        let prefix = zip(a, b).prefix { $0 == $1 }.count
        let suffix = zip(a.dropFirst(prefix).reversed(), b.dropFirst(prefix).reversed()).prefix { $0 == $1 }.count
        return max(a.count, b.count) - prefix - suffix <= 1
    }

    static func normalized(_ text: String) -> String {
        let clean = text.lowercased().replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: #"(?<!\d)\.|\.(?!\d)|-+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[^a-z0-9.\s]"#, with: " ", options: .regularExpression)
        let tokens = clean.split(whereSeparator: \.isWhitespace).map(String.init)
        var converted: [String] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if let tens = tens[token], index + 1 < tokens.count, let digit = numbers[tokens[index + 1]], (1...9).contains(digit) {
                converted.append(String(tens + digit))
                index += 2
            } else if ["a", "one"].contains(token), index + 1 < tokens.count, tokens[index + 1] == "hundred" {
                converted.append("100")
                index += 2
            } else {
                converted.append((tens[token] ?? numbers[token]).map(String.init) ?? token)
                index += 1
            }
        }
        return converted.joined(separator: " ")
    }

    private static let numbers = ["zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19]
    private static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]
    private static let ordinals = ["first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10, "last": -1]

    private static func containsPhrase(_ phrase: String, in text: String) -> Bool {
        " \(text) ".contains(" \(phrase) ")
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func group(_ pattern: String, in text: String) -> String? {
        regex(pattern, in: text).first?.groups.first ?? nil
    }

    private static func regex(_ pattern: String, in text: String) -> [(range: Range<String.Index>, groups: [String?])] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let whole = Range(match.range, in: text) else { return nil }
            return (whole, (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } })
        }
    }
}

private extension String {
    func components(separatedBy expression: NSRegularExpression) -> [String] {
        var start = startIndex
        var parts: [String] = []
        for match in expression.matches(in: self, range: NSRange(startIndex..., in: self)) {
            guard let range = Range(match.range, in: self) else { continue }
            parts.append(String(self[start..<range.lowerBound]))
            start = range.upperBound
        }
        parts.append(String(self[start...]))
        return parts
    }
}
