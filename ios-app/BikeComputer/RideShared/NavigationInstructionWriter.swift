import Foundation

nonisolated extension NavigationInstructionLanguageV1 {
    /// The language of the text sent to the Bicino. English until the
    /// firmware reports a language of its own (localization plan, step 2,
    /// Bluetooth part); the sentence still comes from the templates.
    static let device: Self = .english

    /// The app's language: what the iPhone and Watch show and speak.
    static var app: Self { app(preferredLocalizations: Bundle.main.preferredLocalizations) }

    static func app(preferredLocalizations: [String]) -> Self {
        preferredLocalizations.lazy.compactMap { Self(localization: $0) }.first ?? .english
    }

    /// "de", "fr-CA", "zh-Hant", "zh_TW", "zh-HK" → a template language.
    init?(localization identifier: String) {
        let parts = identifier.replacingOccurrences(of: "_", with: "-").lowercased()
            .split(separator: "-").map(String.init)
        switch parts.first {
        case "en": self = .english
        case "de": self = .german
        case "es": self = .spanish
        case "fr": self = .french
        case "it": self = .italian
        case "zh":
            let traditional = parts.contains("hant") ||
                (!parts.contains("hans") && parts.contains { ["tw", "hk", "mo"].contains($0) })
            self = traditional ? .chineseTraditional : .chineseSimplified
        default: return nil
        }
    }

    var isChinese: Bool { self == .chineseSimplified || self == .chineseTraditional }

    var numberLocale: Locale { Locale(identifier: rawValue) }

    /// The BCP 47 code of the voice that speaks this language: the system
    /// voice's own regional variant when it speaks the language ("en-GB",
    /// "fr-CA", "zh-HK"), otherwise the language's main one.
    func speechVoiceLanguage(systemVoiceLanguage system: String) -> String {
        let parts = system.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        if parts.count >= 2, Self(localization: system) == self,
           let region = parts.last, region.count == 2, region.allSatisfy(\.isLetter) {
            return "\(parts[0].lowercased())-\(region.uppercased())"
        }
        switch self {
        case .english: return "en-US"
        case .german: return "de-DE"
        case .spanish: return "es-ES"
        case .french: return "fr-FR"
        case .italian: return "it-IT"
        case .chineseSimplified: return "zh-CN"
        case .chineseTraditional: return "zh-TW"
        }
    }
}

/// Writes a step's instruction from its data and the templates in
/// `esp32/i18n/device-strings.json` (generated into
/// `InstructionTemplates.generated.swift`). One writer for every reader:
/// the Bicino (`NavigationInstructionLanguageV1.device`), the iPhone and
/// Watch screens and spoken directions (`.app`).
nonisolated enum NavigationInstructionWriterV1 {
    /// A stored step sentence stays well inside the 1,024 bytes the route
    /// contract allows.
    static let maximumStoredBytes = 1_000

    static var riderUsesMetricSystem: Bool { Locale.current.measurementSystem == .metric }

    /// The sentence for one step: the turn, with the walk notices around it.
    static func sentence(
        for turn: NavigationTurnV1,
        in language: NavigationInstructionLanguageV1,
        usesMetricSystem: Bool = riderUsesMetricSystem
    ) -> String {
        var parts: [String] = []
        if let meters = turn.walkBeforeMeters {
            parts.append(walkNotice(meters: meters, in: language, usesMetricSystem: usesMetricSystem))
        }
        parts.append(core(turn, in: language))
        if let meters = turn.walkAfterMeters {
            parts.append(walkNotice(meters: meters, in: language, usesMetricSystem: usesMetricSystem))
        }
        return parts.dropFirst().reduce(parts[0]) { first, second in
            text(.sentences, in: language, ["first": first, "second": second])
        }
    }

    /// The English sentence a step stores beside its data.
    static func storedSentence(for turn: NavigationTurnV1) -> String {
        var sentence = self.sentence(for: turn, in: .english)
        while sentence.utf8.count > maximumStoredBytes { sentence.removeLast() }
        return sentence
    }

    /// Shown instead of the next turn while the rider is off a saved route.
    static func offRoute(in language: NavigationInstructionLanguageV1) -> String {
        text(.offRoute, in: language)
    }

    static func walkNotice(
        meters: Double,
        in language: NavigationInstructionLanguageV1,
        usesMetricSystem: Bool = riderUsesMetricSystem
    ) -> String {
        text(.walkNotice, in: language, [
            "distance": walkLength(meters, in: language, usesMetricSystem: usesMetricSystem)
        ])
    }

    static func walkLength(
        _ meters: Double,
        in language: NavigationInstructionLanguageV1,
        usesMetricSystem: Bool
    ) -> String {
        length(meters, usesMetricSystem: usesMetricSystem, locale: language.numberLocale)
    }

    /// "200 m", "1.8 km", "650 ft" or "1.1 mi", as a rider reads a short
    /// distance: metres to the nearest 10, feet to the nearest 50.
    static func length(_ meters: Double, usesMetricSystem: Bool, locale: Locale) -> String {
        func number(_ value: Double, fractionDigits: Int = 0) -> String {
            value.formatted(.number.precision(.fractionLength(fractionDigits)).locale(locale))
        }
        if usesMetricSystem {
            return meters < 995
                ? "\(number((meters / 10).rounded() * 10)) m"
                : "\(number(meters / 1_000, fractionDigits: 1)) km"
        }
        let feet = meters * 3.280_839_895
        return feet < 975
            ? "\(number((feet / 50).rounded() * 50)) ft"
            : "\(number(meters / 1_609.344, fractionDigits: 1)) mi"
    }

    /// A template with its placeholders filled. In Chinese a Latin street
    /// or place name is set off by a space ("右转进入 Zhongshan Lu"); a
    /// name in Chinese characters is not ("右转进入中山路").
    static func text(
        _ template: NavigationInstructionTemplateV1,
        in language: NavigationInstructionLanguageV1,
        _ values: [String: String] = [:]
    ) -> String {
        var result = NavigationInstructionTemplatesV1.text(template, in: language)
        for name in template.placeholders {
            let token = "{\(name)}"
            guard let range = result.range(of: token) else { continue }
            var value = values[name] ?? ""
            if language.isChinese, name == "street" || name == "place", !value.isEmpty {
                if range.lowerBound > result.startIndex,
                   isIdeograph(result[result.index(before: range.lowerBound)]),
                   let first = value.first, !isIdeograph(first) {
                    value = " " + value
                }
                if range.upperBound < result.endIndex, isIdeograph(result[range.upperBound]),
                   let last = value.last, !isIdeograph(last) {
                    value += " "
                }
            }
            result.replaceSubrange(range, with: value)
        }
        return result
    }

    private static func isIdeograph(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) ||
                (0xF900...0xFAFF).contains($0.value)
        }
    }

    private static func core(_ turn: NavigationTurnV1, in language: NavigationInstructionLanguageV1) -> String {
        let street = turn.street
        func form(_ plain: NavigationInstructionTemplateV1, _ onto: NavigationInstructionTemplateV1?) -> String {
            if let street, let onto { return text(onto, in: language, ["street": street]) }
            return text(plain, in: language)
        }
        switch turn.kind {
        case .depart: return form(.depart, .departOnto)
        case .straight: return form(.continue, .continueOnto)
        case .bearLeft: return form(.bearLeft, .bearLeftOnto)
        case .bearRight: return form(.bearRight, .bearRightOnto)
        case .left: return form(.turnLeft, .turnLeftOnto)
        case .right: return form(.turnRight, .turnRightOnto)
        case .sharpLeft: return form(.sharpLeft, .sharpLeftOnto)
        case .sharpRight: return form(.sharpRight, .sharpRightOnto)
        case .uTurn: return form(.uTurn, .uTurnOnto)
        case .keepLeft: return form(.keepLeft, .keepLeftOnto)
        case .keepRight: return form(.keepRight, .keepRightOnto)
        case .merge: return form(.merge, .mergeOnto)
        case .roundabout:
            if let exit = turn.exit,
               let ordinal = NavigationInstructionTemplatesV1.exitOrdinal(exit, in: language) {
                if let street {
                    return text(.roundaboutTakeExitOnto, in: language, ["exit": ordinal, "street": street])
                }
                return text(.roundaboutTakeExit, in: language, ["exit": ordinal])
            }
            return form(.roundaboutEnter, .roundaboutEnterOnto)
        case .roundaboutStraight: return form(.roundaboutStraight, .roundaboutStraightOnto)
        case .roundaboutLeft: return form(.roundaboutLeft, .roundaboutLeftOnto)
        case .roundaboutRight: return form(.roundaboutRight, .roundaboutRightOnto)
        case .exitRoundabout: return form(.exitRoundabout, .exitRoundaboutOnto)
        case .ferry: return form(.ferry, .ferryOnto)
        case .arrive: return text(.arrive, in: language)
        case .arriveLeft: return text(.arriveLeft, in: language)
        case .arriveRight: return text(.arriveRight, in: language)
        case .arriveAt:
            guard let place = turn.place else { return text(.arrive, in: language) }
            return text(.arriveAt, in: language, ["place": place])
        case .continueTo:
            guard let place = turn.place else { return form(.continue, .continueOnto) }
            return text(.continueTo, in: language, ["place": place])
        case .followGPXRoute: return text(.followGPXRoute, in: language)
        case .followStravaRoute: return text(.followStravaRoute, in: language)
        case .rejoinRoute: return text(.rejoinRoute, in: language)
        }
    }
}

/// Reads a step's data from an English sentence, for steps saved before
/// steps carried their data and for route-service maneuvers without
/// `street` or `exit` (a route saved earlier, an older server). The text is
/// the route service's English, the app's own English sentences or Apple
/// Maps' English that the app stored.
nonisolated enum NavigationTurnReaderV1 {
    static func turn(fromEnglish instruction: String, maneuver: ManeuverV1) -> NavigationTurnV1 {
        var text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        var walkBefore: Double?
        var walkAfter: Double?
        if let (meters, rest) = leadingWalkNotice(in: text) {
            walkBefore = meters
            text = rest
        }
        if let (meters, rest) = trailingWalkNotice(in: text) {
            walkAfter = meters
            text = rest
        }
        func make(_ kind: NavigationTurnKindV1, street: String? = nil, exit: Int? = nil, place: String? = nil) -> NavigationTurnV1 {
            NavigationTurnV1(kind: kind, street: street, exit: exit, place: place,
                             walkBeforeMeters: walkBefore, walkAfterMeters: walkAfter)
        }
        let bare = text.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let lower = bare.lowercased()
        switch bare {
        case NavigationInstructionTemplatesV1.text(.rejoinRoute, in: .english): return make(.rejoinRoute)
        case NavigationInstructionTemplatesV1.text(.followGPXRoute, in: .english): return make(.followGPXRoute)
        case NavigationInstructionTemplatesV1.text(.followStravaRoute, in: .english): return make(.followStravaRoute)
        default: break
        }
        if let place = remainder(of: bare, after: "Continue to ") {
            return make(.continueTo, place: place)
        }
        if lower.contains("destination is on the left") || lower.contains("destination is on your left") {
            return make(.arriveLeft)
        }
        if lower.contains("destination is on the right") || lower.contains("destination is on your right") {
            return make(.arriveRight)
        }
        if let place = remainder(of: bare, after: "Arrive at ") {
            let generic = ["destination", "the destination", "your destination"]
            return generic.contains(place.lowercased()) ? make(.arrive) : make(.arriveAt, place: place)
        }
        if maneuver == .arrive { return make(.arrive) }
        let street = street(inEnglish: bare)
        let wording = street.map { bare.replacingOccurrences(of: $0, with: "") }?.lowercased() ?? lower
        switch maneuver {
        case .roundabout:
            if let exit = roundaboutExit(inEnglish: wording) {
                return make(.roundabout, street: street, exit: exit)
            }
            if wording.contains("continue straight") { return make(.roundaboutStraight, street: street) }
            if wording.contains("turn left") { return make(.roundaboutLeft, street: street) }
            if wording.contains("turn right") { return make(.roundaboutRight, street: street) }
            return make(.roundabout, street: street)
        case .slightLeft:
            return make(wording.contains("keep left") ? .keepLeft
                        : wording.contains("merge") ? .merge : .bearLeft, street: street)
        case .slightRight:
            return make(wording.contains("keep right") ? .keepRight
                        : wording.contains("merge") ? .merge : .bearRight, street: street)
        case .straight, .unknown:
            if wording.contains("exit the roundabout") { return make(.exitRoundabout, street: street) }
            if wording.contains("ferry") { return make(.ferry, street: street) }
            if wording.contains("merge") { return make(.merge, street: street) }
            if wording.hasPrefix("start") || wording.hasPrefix("head ") { return make(.depart, street: street) }
            return make(.straight, street: street)
        default:
            return make(NavigationTurnKindV1(maneuver: maneuver), street: street)
        }
    }

    /// The street after "onto" ("Turn left onto Main Street.") or "on"
    /// ("Continue on Main Street.", "Keep left to stay on Main Street.").
    /// A way that is not a name ("the path") gives none.
    static func street(inEnglish instruction: String) -> String? {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = text.range(of: " onto ", options: [.backwards, .caseInsensitive]) ??
            text.range(of: " on ", options: .caseInsensitive)
        guard let marker else { return nil }
        var name = text[marker.upperBound...]
        if let heading = name.range(of: " toward ") { name = name[..<heading.lowerBound] }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;:")))
        guard let first = trimmed.first, !first.isLowercase else { return nil }
        return NavigationTurnV1.name(trimmed)
    }

    private static let englishOrdinals = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"
    ]

    /// "take the 2nd exit", "take the second exit".
    static func roundaboutExit(inEnglish text: String) -> Int? {
        let lower = text.lowercased()
        for number in NavigationTurnV1.exitRange {
            let suffix = number == 1 ? "st" : number == 2 ? "nd" : number == 3 ? "rd" : "th"
            if lower.contains(" \(number)\(suffix) exit") || lower.contains(" \(englishOrdinals[number - 1]) exit") {
                return number
            }
        }
        return nil
    }

    private static func remainder(of text: String, after prefix: String) -> String? {
        guard text.hasPrefix(prefix) else { return nil }
        return NavigationTurnV1.name(String(text.dropFirst(prefix.count)))
    }

    /// "Walk your bike 200 m." as the app wrote it before steps carried
    /// their data, with the length in metres.
    private static let walkPrefix = "Walk your bike "

    private static func leadingWalkNotice(in text: String) -> (Double, String)? {
        guard text.hasPrefix(walkPrefix), let end = text.range(of: ". ") else { return nil }
        guard let meters = meters(in: String(text[text.index(text.startIndex, offsetBy: walkPrefix.count)..<end.lowerBound])) else {
            return nil
        }
        return (meters, String(text[end.upperBound...]))
    }

    private static func trailingWalkNotice(in text: String) -> (Double, String)? {
        guard let start = text.range(of: " " + walkPrefix, options: .backwards), text.hasSuffix(".") else {
            return nil
        }
        let length = text[start.upperBound...].dropLast()
        guard let meters = meters(in: String(length)) else { return nil }
        return (meters, String(text[..<start.lowerBound]))
    }

    private static func meters(in length: String) -> Double? {
        let parts = length.split(separator: " ")
        guard parts.count == 2,
              let value = Double(parts[0].replacingOccurrences(of: ",", with: ".")), value > 0 else {
            return nil
        }
        switch parts[1] {
        case "m": return value
        case "km": return value * 1_000
        case "ft": return value / 3.280_839_895
        case "mi": return value * 1_609.344
        default: return nil
        }
    }
}
