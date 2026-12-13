import Foundation

/// Spoken turn-by-turn directions on iPhone. Riders turn them on in
/// settings; until then the key is absent and nothing is spoken.
nonisolated enum SpokenDirectionsPreference {
    static let enabledDefaultsKey = "navigation.spokenDirections.enabled.v1"
    static let defaultEnabled = false

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledDefaultsKey) as? Bool ?? defaultEnabled
    }

    /// Prompts play with the screen locked only when the build declares the
    /// `audio` background mode. Debug and Release both do; a build without
    /// it tells riders to keep Bicino open on screen.
    static func speaksInBackground(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> Bool {
        (infoDictionary?["UIBackgroundModes"] as? [String])?.contains("audio") ?? false
    }

    static func settingsFooter(speaksInBackground: Bool) -> String {
        speaksInBackground
            ? String(localized: "Reads turn-by-turn directions aloud on iPhone while navigating, and lowers other audio while speaking.")
            : String(localized: "Reads turn-by-turn directions aloud on iPhone while navigating with Bicino open on screen, and lowers other audio while speaking.")
    }
}

/// What the navigation engine reports for spoken directions.
nonisolated enum SpokenDirectionsEventV1: Equatable {
    /// A navigation session began; earlier announcements no longer apply.
    case started
    /// Guidance toward the next maneuver after one location fix.
    case progress(SpokenDirectionsProgressV1)
    /// Another route replaced the one being followed: a reroute or a detour.
    case rerouted
    /// A detour ended back on the saved route.
    case rejoinedRoute
    /// The rider reached the destination. `turn` is the arrival step,
    /// which may say on which side the destination is.
    case arrived(turn: NavigationTurnV1?)
    /// Navigation ended.
    case stopped
}

/// One fix's guidance. The step is data, spoken as a full sentence in the
/// app's language, not the shortened text shown on the bike computer.
nonisolated struct SpokenDirectionsProgressV1: Equatable {
    let routeID: UUID
    let navigationGeneration: UInt32
    let stepIndex: Int
    let turn: NavigationTurnV1
    let maneuver: ManeuverV1
    let distanceToManeuverMeters: Double
    /// Core Location speed; negative when unknown.
    let speedMetersPerSecond: Double
    let isOffRoute: Bool
    /// Saved routes show "Off route" instead of rerouting; say so once.
    let announcesOffRoute: Bool
}

nonisolated struct SpokenDirectionsAnnouncementV1: Equatable {
    enum Kind: Equatable {
        /// The next maneuver, said once when a route starts.
        case preview
        /// The early alert, with the distance to the maneuver.
        case early
        /// The short prompt just before the maneuver.
        case now
        case reroute
        case rejoin
        case offRoute
        case arrival
    }

    let text: String
    let kind: Kind

    /// Urgent announcements cut off a less urgent one being spoken.
    var isUrgent: Bool {
        switch kind {
        case .now, .reroute, .rejoin, .arrival:
            true
        case .preview, .early, .offRoute:
            false
        }
    }
}

nonisolated enum SpokenDirectionsActionV1: Equatable {
    case speak(SpokenDirectionsAnnouncementV1)
    /// Stop speaking now: navigation ended before arrival.
    case silence
}

/// An urgent announcement interrupts a non-urgent one; everything else
/// waits its turn, so two close maneuvers are both heard in full.
nonisolated enum SpokenDirectionsQueuePolicyV1 {
    static func shouldInterrupt(
        speaking current: SpokenDirectionsAnnouncementV1.Kind?,
        with incoming: SpokenDirectionsAnnouncementV1
    ) -> Bool {
        guard let current else { return false }
        return incoming.isUrgent &&
            !SpokenDirectionsAnnouncementV1(text: "", kind: current).isUrgent
    }
}

/// Decides what to say for each navigation event. Each step gets at most
/// one preview, one early alert and one "now" prompt, in that order; a
/// phase is never said again once it, or a later phase, was reached.
nonisolated struct SpokenDirectionsPlannerV1 {
    enum Phase: Int, Comparable {
        case preview
        case early
        case now

        static func < (lhs: Phase, rhs: Phase) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct StepKey: Hashable {
        let routeID: UUID
        let navigationGeneration: UInt32
        let stepIndex: Int
    }

    /// Used while Core Location has no speed: about 18 km/h.
    static let assumedSpeedMetersPerSecond = 5.0
    /// Early alert about 30 s ahead, between 150 m and 450 m.
    static let earlyAlertLeadSeconds = 30.0
    static let earlyAlertDistanceRange = 150.0...450.0
    /// "Now" prompt about 6 s ahead, between 30 m and 80 m. The navigation
    /// runtime moves to the next step 20 m before a maneuver, so the
    /// prompt always fires first.
    static let nowPromptLeadSeconds = 6.0
    static let nowPromptDistanceRange = 30.0...80.0

    let usesMetricSystem: Bool
    /// What the announcements are written in: the app's language.
    let language: NavigationInstructionLanguageV1
    private(set) var spokenPhases: [StepKey: Phase] = [:]
    private var needsPreview = true
    private var pendingPrefix: (text: String, kind: SpokenDirectionsAnnouncementV1.Kind)?
    private var offRouteAnnounced = false
    private var hasArrived = false

    init(usesMetricSystem: Bool, language: NavigationInstructionLanguageV1) {
        self.usesMetricSystem = usesMetricSystem
        self.language = language
    }

    private func phrase(_ template: NavigationInstructionTemplateV1, _ values: [String: String] = [:]) -> String {
        NavigationInstructionWriterV1.text(template, in: language, values)
    }

    static func effectiveSpeed(_ speedMetersPerSecond: Double) -> Double {
        guard speedMetersPerSecond.isFinite, speedMetersPerSecond >= 0.5 else {
            return assumedSpeedMetersPerSecond
        }
        return min(max(speedMetersPerSecond, 3), 15)
    }

    static func earlyAlertDistance(speedMetersPerSecond: Double) -> Double {
        let distance = effectiveSpeed(speedMetersPerSecond) * earlyAlertLeadSeconds
        return min(max(distance, earlyAlertDistanceRange.lowerBound), earlyAlertDistanceRange.upperBound)
    }

    static func nowPromptDistance(speedMetersPerSecond: Double) -> Double {
        let distance = effectiveSpeed(speedMetersPerSecond) * nowPromptLeadSeconds
        return min(max(distance, nowPromptDistanceRange.lowerBound), nowPromptDistanceRange.upperBound)
    }

    mutating func reset() {
        spokenPhases = [:]
        needsPreview = true
        pendingPrefix = nil
        offRouteAnnounced = false
        hasArrived = false
    }

    mutating func handle(_ event: SpokenDirectionsEventV1) -> SpokenDirectionsActionV1? {
        switch event {
        case .started:
            reset()
            return nil
        case .rerouted:
            guard !hasArrived else { return nil }
            pendingPrefix = (phrase(.speechRerouting), .reroute)
            needsPreview = true
            offRouteAnnounced = false
            return nil
        case .rejoinedRoute:
            guard !hasArrived else { return nil }
            pendingPrefix = (phrase(.speechBackOnRoute), .rejoin)
            needsPreview = true
            offRouteAnnounced = false
            return nil
        case .progress(let progress):
            return handle(progress)
        case .arrived(let turn):
            guard !hasArrived else { return nil }
            hasArrived = true
            pendingPrefix = nil
            return .speak(SpokenDirectionsAnnouncementV1(
                text: arrivalText(turn: turn),
                kind: .arrival
            ))
        case .stopped:
            // Arrival stops navigation right after it is announced; let it
            // finish. A rider ending navigation early wants silence.
            let arrived = hasArrived
            reset()
            return arrived ? nil : .silence
        }
    }

    private mutating func handle(_ progress: SpokenDirectionsProgressV1) -> SpokenDirectionsActionV1? {
        guard !hasArrived,
              progress.distanceToManeuverMeters.isFinite,
              progress.distanceToManeuverMeters >= 0 else { return nil }
        if progress.isOffRoute {
            // Online routes reroute instead; saved routes ask to go back.
            guard progress.announcesOffRoute, !offRouteAnnounced else { return nil }
            offRouteAnnounced = true
            return .speak(SpokenDirectionsAnnouncementV1(
                text: phrase(.speechOffRoute),
                kind: .offRoute
            ))
        }
        offRouteAnnounced = false

        let key = StepKey(
            routeID: progress.routeID,
            navigationGeneration: progress.navigationGeneration,
            stepIndex: progress.stepIndex
        )
        let distance = progress.distanceToManeuverMeters
        let phase: Phase?
        if distance <= Self.nowPromptDistance(speedMetersPerSecond: progress.speedMetersPerSecond) {
            phase = .now
        } else if distance <= Self.earlyAlertDistance(speedMetersPerSecond: progress.speedMetersPerSecond) {
            phase = .early
        } else {
            phase = needsPreview ? .preview : nil
        }
        needsPreview = false
        let prefix = pendingPrefix
        pendingPrefix = nil

        var body: String?
        var kind: SpokenDirectionsAnnouncementV1.Kind?
        if let phase, spokenPhases[key].map({ $0 < phase }) ?? true {
            spokenPhases[key] = phase
            body = text(for: phase, progress: progress)
            kind = Self.kind(for: phase)
        }
        if let prefix {
            // Back on a route whose next maneuver was already announced:
            // say only that guidance resumed, never the same step again.
            let text = Self.joined([prefix.text, body].compactMap { $0 }, in: language)
            return .speak(SpokenDirectionsAnnouncementV1(text: text, kind: prefix.kind))
        }
        guard let body, let kind else { return nil }
        return .speak(SpokenDirectionsAnnouncementV1(text: body, kind: kind))
    }

    private static func kind(for phase: Phase) -> SpokenDirectionsAnnouncementV1.Kind {
        switch phase {
        case .preview: .preview
        case .early: .early
        case .now: .now
        }
    }

    /// nil when the phase says nothing: arrival is announced on `.arrived`.
    private func text(for phase: Phase, progress: SpokenDirectionsProgressV1) -> String? {
        let distance = SpokenDirectionsDistancePhrase.text(
            meters: progress.distanceToManeuverMeters,
            usesMetricSystem: usesMetricSystem,
            language: language
        )
        if progress.maneuver == .arrive {
            return phase == .now ? nil : phrase(.speechDestinationIn, ["distance": distance])
        }
        let instruction = NavigationInstructionWriterV1.sentence(
            for: progress.turn,
            in: language,
            usesMetricSystem: usesMetricSystem
        )
        switch phase {
        case .preview, .early:
            return Self.sentence(
                phrase(.speechIn, ["distance": distance, "instruction": Self.continuation(instruction, in: language)]),
                in: language
            )
        case .now:
            return Self.sentence(instruction, in: language)
        }
    }

    /// "You have arrived.", followed by the side of the road the
    /// destination is on when the route says so.
    func arrivalText(turn: NavigationTurnV1?) -> String {
        let arrived = phrase(.speechArrived)
        guard let turn, turn.kind == .arriveLeft || turn.kind == .arriveRight else { return arrived }
        let side = NavigationInstructionWriterV1.sentence(for: NavigationTurnV1(kind: turn.kind), in: language)
        return Self.joined([arrived, Self.sentence(side, in: language)], in: language)
    }

    /// Sentences one after another: a space between them, none in Chinese.
    static func joined(_ sentences: [String], in language: NavigationInstructionLanguageV1) -> String {
        sentences.joined(separator: language.isChinese ? "" : " ")
    }

    /// Trimmed, non-empty and ending with punctuation.
    static func sentence(_ instruction: String, in language: NavigationInstructionLanguageV1) -> String {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let stop = language.isChinese ? "。" : "."
        guard let last = trimmed.last else {
            return NavigationInstructionWriterV1.sentence(for: NavigationTurnV1(kind: .straight), in: language) + stop
        }
        return ".!?。！？".contains(last) ? trimmed : trimmed + stop
    }

    /// "Turn left onto Main Street" → "turn left onto Main Street" so it
    /// can follow "In 200 meters,". Words like "US-101" keep their case,
    /// German keeps its capitals and Chinese has none.
    static func continuation(_ sentence: String, in language: NavigationInstructionLanguageV1) -> String {
        guard [.english, .spanish, .french, .italian].contains(language) else { return sentence }
        guard let first = sentence.first, first.isUppercase else { return sentence }
        let firstWord = sentence.prefix { !$0.isWhitespace }
        guard firstWord.dropFirst().allSatisfy({ !$0.isUppercase && !$0.isNumber }) else {
            return sentence
        }
        return first.lowercased() + sentence.dropFirst()
    }
}

/// Rounded distances read aloud: metres/kilometres or feet/miles, in the
/// announcement's language.
nonisolated enum SpokenDirectionsDistancePhrase {
    static func text(
        meters: Double,
        usesMetricSystem: Bool,
        language: NavigationInstructionLanguageV1
    ) -> String {
        let meters = max(meters, 0)
        return usesMetricSystem ? metric(meters, language) : imperial(meters, language)
    }

    private static func metric(_ meters: Double, _ language: NavigationInstructionLanguageV1) -> String {
        let step = meters < 100 ? 10.0 : 50.0
        let rounded = max((meters / step).rounded() * step, 10)
        if rounded < 1_000 {
            return whole(rounded, .distanceMeters, language)
        }
        return count(meters / 1_000, one: .distanceKilometer, many: .distanceKilometers, language)
    }

    private static func imperial(_ meters: Double, _ language: NavigationInstructionLanguageV1) -> String {
        let feet = meters / 0.3048
        let rounded = max((feet / 50).rounded() * 50, 50)
        if rounded < 1_000 {
            return whole(rounded, .distanceFeet, language)
        }
        return count(meters / 1_609.344, one: .distanceMile, many: .distanceMiles, language)
    }

    private static func whole(
        _ value: Double,
        _ template: NavigationInstructionTemplateV1,
        _ language: NavigationInstructionLanguageV1
    ) -> String {
        NavigationInstructionWriterV1.text(template, in: language, ["number": String(Int(value))])
    }

    /// One decimal below 10 ("1.5 kilometers", "1,5 Kilometern"), whole above.
    private static func count(
        _ value: Double,
        one: NavigationInstructionTemplateV1,
        many: NavigationInstructionTemplateV1,
        _ language: NavigationInstructionLanguageV1
    ) -> String {
        let rounded = value < 10 ? (value * 10).rounded() / 10 : value.rounded()
        if rounded == 1 { return NavigationInstructionWriterV1.text(one, in: language) }
        let number = rounded.formatted(
            .number.precision(.fractionLength(0...1)).grouping(.never).locale(language.numberLocale)
        )
        return NavigationInstructionWriterV1.text(many, in: language, ["number": number])
    }
}
