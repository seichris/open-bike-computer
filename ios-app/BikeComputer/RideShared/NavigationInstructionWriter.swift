import Foundation

nonisolated extension NavigationInstructionLanguageV1 {
    /// Stable placeholder for route snapshots. The packet encoder renders
    /// the structured turn in the connected Bicino's negotiated language.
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
/// Watch screens and spoken directions (`.app`), and the English sentence a
/// route stores (`storedSentence`). A step whose saved sentence no reader
/// understands (`NavigationTurnV1.verbatim`) keeps that sentence for every
/// one of them.
nonisolated enum NavigationInstructionWriterV1 {
    /// A stored step sentence stays well inside the 1,024 bytes the route
    /// contract allows.
    static let maximumStoredBytes = 1_000

    static var riderUsesMetricSystem: Bool { Locale.current.measurementSystem == .metric }

    /// The sentence for one step: the turn, with the walk notices and the
    /// crossing around it.
    static func sentence(
        for turn: NavigationTurnV1,
        in language: NavigationInstructionLanguageV1,
        usesMetricSystem: Bool = riderUsesMetricSystem
    ) -> String {
        if let verbatim = turn.verbatim { return verbatim }
        var parts: [String] = []
        if let meters = turn.walkBeforeMeters {
            parts.append(walkNotice(meters: meters, in: language, usesMetricSystem: usesMetricSystem))
        }
        if turn.usesCrosswalk { parts.append(text(.useCrosswalk, in: language)) }
        var main = core(turn, in: language)
        if let toward = turn.toward {
            main = text(.toward, in: language, ["instruction": main, "toward": toward])
        }
        parts.append(main)
        if let meters = turn.walkAfterMeters {
            parts.append(walkNotice(meters: meters, in: language, usesMetricSystem: usesMetricSystem))
        }
        return parts.dropFirst().reduce(parts[0]) { first, second in
            text(.sentences, in: language, ["first": first, "second": second])
        }
    }

    /// The English sentence a route stores for a step. It is the step's
    /// data in the form every app version reads, so it does not depend on
    /// the phone that writes it: walks are always in metres, and
    /// `NavigationTurnReaderV1` reads every field back exactly.
    ///
    /// The plain sentence is stored when it reads back as the step's data.
    /// A name that makes it read otherwise ("Hauptstr.", "A toward B", a
    /// stop named "Dropped Pin" or "Destination") is stored in quotation
    /// marks instead, every name of the step quoted and a quotation mark in
    /// a name doubled: `Turn left onto "Hauptstr."`. An earlier app version
    /// shows that sentence as it is.
    static func storedSentence(for turn: NavigationTurnV1) -> String {
        if let verbatim = turn.verbatim {
            var text = verbatim
            while text.utf8.count > maximumStoredBytes { text.removeLast() }
            return text
        }
        return fitted(turn, maximumBytes: maximumStoredBytes, storedForm)
    }

    private static func storedForm(_ turn: NavigationTurnV1) -> String {
        let plain = sentence(for: turn, in: .english, usesMetricSystem: true)
        var marked = turn
        marked.street = turn.street.map(quoted)
        marked.place = turn.place.map(quoted)
        marked.toward = turn.toward.map(quoted)
        let quotedSentence = sentence(for: marked, in: .english, usesMetricSystem: true)
        guard quotedSentence != plain else { return plain }
        let maneuver = turn.kind.maneuver
        return NavigationTurnReaderV1.turn(fromStored: plain, maneuver: maneuver) ==
            NavigationTurnReaderV1.turn(fromStored: quotedSentence, maneuver: maneuver) ? plain : quotedSentence
    }

    /// A name in quotation marks, a quotation mark in it doubled:
    /// `Hauptstr.` becomes `"Hauptstr."`.
    static func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// The line the iPhone, the Watch and the Bicino show. The arrow
    /// already says "go on", so a plain continue shows only its street;
    /// every other step is its whole sentence.
    static func displaySentence(
        for turn: NavigationTurnV1,
        in language: NavigationInstructionLanguageV1,
        usesMetricSystem: Bool = riderUsesMetricSystem
    ) -> String {
        if turn.kind == .straight, let street = turn.street, turn.toward == nil, !turn.usesCrosswalk,
           turn.walkBeforeMeters == nil, turn.walkAfterMeters == nil {
            return street
        }
        return sentence(for: turn, in: language, usesMetricSystem: usesMetricSystem)
    }

    /// The Bicino's line in at most `maximumBytes` of UTF-8, after
    /// `spelling` makes it drawable. The maneuver, the exit and the walk
    /// notices are kept; the street and place names give way first.
    static func deviceSentence(
        for turn: NavigationTurnV1,
        maximumBytes: Int,
        usesMetricSystem: Bool = riderUsesMetricSystem,
        spelling: (String) -> String = { $0 }
    ) -> String {
        fitted(turn, maximumBytes: maximumBytes) {
            spelling(displaySentence(for: $0, in: .device, usesMetricSystem: usesMetricSystem))
        }
    }

    /// What `write` makes of `turn`, within `maximumBytes`: the road sign's
    /// destination is left out first, then the street and the place are cut
    /// from their end, so the words of the maneuver stay whole. Only a budget
    /// too small for those is met by cutting the sentence itself.
    static func fitted(
        _ turn: NavigationTurnV1,
        maximumBytes: Int,
        _ write: (NavigationTurnV1) -> String
    ) -> String {
        guard maximumBytes > 0 else { return "" }
        var turn = turn
        var text = write(turn)
        if text.utf8.count <= maximumBytes { return text }
        if turn.toward != nil {
            turn.toward = nil
            text = write(turn)
            if text.utf8.count <= maximumBytes { return text }
        }
        for name in [\NavigationTurnV1.street, \NavigationTurnV1.place] {
            guard var value = turn[keyPath: name] else { continue }
            while !value.isEmpty {
                let excess = text.utf8.count - maximumBytes
                // Most of the cut at once, then a character at a time:
                // spelling may change a name's length.
                let target = max(value.utf8.count - max(excess, 1), 0)
                while value.utf8.count > target, !value.isEmpty { value.removeLast() }
                turn[keyPath: name] = NavigationTurnV1.name(value)
                text = write(turn)
                if text.utf8.count <= maximumBytes { return text }
            }
            turn[keyPath: name] = nil
        }
        // If the full road qualifier cannot fit, retain a complete action
        // (and any walk notice) before resorting to a UTF-8 cut.
        turn.staysOnStreet = false
        text = write(turn)
        while text.utf8.count > maximumBytes { text.removeLast() }
        return text.trimmingCharacters(in: .whitespaces)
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
        // Coarse distance rounding must never turn a positive walk into
        // “0 m” or “0 ft”. The reader needs a positive distance to separate
        // a walk notice from the street that precedes it.
        if meters < 10 {
            let distance = usesMetricSystem ? meters : meters * 3.280_839_895
            let number = max(1, distance.rounded()).formatted(.number.locale(language.numberLocale))
            return number + (usesMetricSystem ? " m" : " ft")
        }
        return length(meters, usesMetricSystem: usesMetricSystem, locale: language.numberLocale)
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

    /// A planned stop's name: the app's own name of a dropped pin or the
    /// rider's location in `language`, otherwise the name as entered.
    static func stopName(_ turn: NavigationTurnV1, in language: NavigationInstructionLanguageV1) -> String? {
        switch turn.kind {
        case .arriveAtDroppedPin: text(.placeDroppedPin, in: language)
        case .arriveAtCurrentLocation: text(.placeCurrentLocation, in: language)
        case .arriveAt: turn.place
        default: nil
        }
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
            if language.isChinese, ["street", "place", "toward"].contains(name), !value.isEmpty {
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

    fileprivate static func stayOnRoad(
        _ instruction: String, street: String?, in language: NavigationInstructionLanguageV1
    ) -> String {
        if let street {
            return text(.stayOnStreet, in: language, ["instruction": instruction, "street": street])
        }
        return text(.stayOnRoad, in: language, ["instruction": instruction])
    }

    private static func core(_ turn: NavigationTurnV1, in language: NavigationInstructionLanguageV1) -> String {
        let street = turn.street
        func form(_ plain: NavigationInstructionTemplateV1, _ onto: NavigationInstructionTemplateV1?) -> String {
            if turn.staysOnStreet {
                return stayOnRoad(text(plain, in: language), street: street, in: language)
            }
            if let street, let onto { return text(onto, in: language, ["street": street]) }
            return text(plain, in: language)
        }
        func headed(
            _ plain: NavigationInstructionTemplateV1, _ onto: NavigationInstructionTemplateV1,
            _ heading: NavigationInstructionTemplateV1, _ headingOnto: NavigationInstructionTemplateV1
        ) -> String {
            guard let compass = turn.heading else { return form(plain, onto) }
            let word = NavigationInstructionTemplatesV1.compassHeading(compass, in: language)
            if let street { return text(headingOnto, in: language, ["heading": word, "street": street]) }
            return text(heading, in: language, ["heading": word])
        }
        switch turn.kind {
        case .depart: return headed(.depart, .departOnto, .departHeading, .departHeadingOnto)
        case .walk: return headed(.walk, .walkOnto, .walkHeading, .walkHeadingOnto)
        case .straight: return form(.continue, .continueOnto)
        case .bearLeft: return form(.bearLeft, .bearLeftOnto)
        case .bearRight: return form(.bearRight, .bearRightOnto)
        case .left: return form(.turnLeft, .turnLeftOnto)
        case .right: return form(.turnRight, .turnRightOnto)
        case .sharpLeft: return form(.sharpLeft, .sharpLeftOnto)
        case .sharpRight: return form(.sharpRight, .sharpRightOnto)
        case .uTurn:
            if street == nil, let place = turn.place { return text(.uTurnAt, in: language, ["place": place]) }
            return form(.uTurn, .uTurnOnto)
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
        case .ferry:
            if let place = turn.place { return text(.ferryTo, in: language, ["place": place]) }
            return form(.ferry, .ferryOnto)
        case .arrive: return text(.arrive, in: language)
        case .arriveLeft: return text(.arriveLeft, in: language)
        case .arriveRight: return text(.arriveRight, in: language)
        case .arriveAt, .arriveAtDroppedPin, .arriveAtCurrentLocation:
            guard let place = stopName(turn, in: language) else { return text(.arrive, in: language) }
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

/// Reads a step's data from its saved sentence. A sentence the templates
/// wrote (`NavigationInstructionWriterV1.storedSentence`) is read back
/// exactly. A sentence saved by an earlier app version is read as well as
/// it can be: the route service's English, Apple Maps' English, and Apple
/// Maps' wording in the other languages `MapKitStepLanguageV1` reads. A
/// sentence none of them understands is kept as it is
/// (`NavigationTurnV1.verbatim`) rather than read as a plain continue.
nonisolated enum NavigationTurnReaderV1 {
    static func turn(
        fromStored instruction: String,
        maneuver: ManeuverV1,
        isFirstStep: Bool = false
    ) -> NavigationTurnV1 {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if let turn = templateTurn(text) { return turn }
        if isEnglish(text) { return providerTurn(fromEnglish: text, maneuver: maneuver) }
        if let turn = MapKitStepLanguageV1.savedTurn(from: text, maneuver: maneuver, isFirstStep: isFirstStep) {
            return turn
        }
        return NavigationTurnV1(kind: NavigationTurnKindV1(maneuver: maneuver), verbatim: text)
    }

    // MARK: The templates' English

    private struct Pattern {
        let kind: NavigationTurnKindV1
        let staysOnStreet: Bool
        let expression: NSRegularExpression
        let fields: [String]
        let literalLength: Int
        /// The words before the first name: a quick test before the
        /// expression.
        let prefix: String
        /// Names in quotation marks (`NavigationInstructionWriterV1.quoted`).
        let quoted: Bool
    }

    /// Each sentence form a turn can take, with the kind it stands for.
    private static let templateKinds: [(NavigationInstructionTemplateV1, NavigationTurnKindV1)] = [
        (.depart, .depart), (.departOnto, .depart), (.departHeading, .depart), (.departHeadingOnto, .depart),
        (.walk, .walk), (.walkOnto, .walk), (.walkHeading, .walk), (.walkHeadingOnto, .walk),
        (.continue, .straight), (.continueOnto, .straight),
        (.bearLeft, .bearLeft), (.bearLeftOnto, .bearLeft), (.bearRight, .bearRight), (.bearRightOnto, .bearRight),
        (.turnLeft, .left), (.turnLeftOnto, .left), (.turnRight, .right), (.turnRightOnto, .right),
        (.sharpLeft, .sharpLeft), (.sharpLeftOnto, .sharpLeft), (.sharpRight, .sharpRight),
        (.sharpRightOnto, .sharpRight), (.uTurn, .uTurn), (.uTurnOnto, .uTurn), (.uTurnAt, .uTurn),
        (.keepLeft, .keepLeft), (.keepLeftOnto, .keepLeft), (.keepRight, .keepRight), (.keepRightOnto, .keepRight),
        (.merge, .merge), (.mergeOnto, .merge),
        (.roundaboutEnter, .roundabout), (.roundaboutEnterOnto, .roundabout),
        (.roundaboutTakeExit, .roundabout), (.roundaboutTakeExitOnto, .roundabout),
        (.roundaboutStraight, .roundaboutStraight), (.roundaboutStraightOnto, .roundaboutStraight),
        (.roundaboutLeft, .roundaboutLeft), (.roundaboutLeftOnto, .roundaboutLeft),
        (.roundaboutRight, .roundaboutRight), (.roundaboutRightOnto, .roundaboutRight),
        (.exitRoundabout, .exitRoundabout), (.exitRoundaboutOnto, .exitRoundabout),
        (.ferry, .ferry), (.ferryOnto, .ferry), (.ferryTo, .ferry),
        (.arrive, .arrive), (.arriveLeft, .arriveLeft), (.arriveRight, .arriveRight), (.arriveAt, .arriveAt),
        (.continueTo, .continueTo), (.followGPXRoute, .followGPXRoute),
        (.followStravaRoute, .followStravaRoute), (.rejoinRoute, .rejoinRoute)
    ]

    /// The quoted forms first: their names are read exactly. Then the plain
    /// forms, a form without names first, then the longer wording: "Arrive
    /// at the destination" before "Arrive at {place}".
    private static let patterns: [Pattern] = {
        let english = NavigationInstructionLanguageV1.english
        let exits = NavigationTurnV1.exitRange.compactMap {
            NavigationInstructionTemplatesV1.exitOrdinal($0, in: english)
        }
        let headings = NavigationCompassHeadingV1.allCases.map {
            NavigationInstructionTemplatesV1.compassHeading($0, in: english)
        }
        func forms(quoted: Bool) -> [Pattern] {
            let name = quoted ? "\"((?:[^\"]|\"\")*)\"" : "(.+?)"
            let toward = NSRegularExpression.escapedPattern(
                for: NavigationInstructionTemplatesV1.text(.toward, in: english)
            ).replacingOccurrences(of: "\\{instruction\\}", with: "")
                .replacingOccurrences(of: "\\{toward\\}", with: quoted ? name : "(.+)")
            // The app's own stop names are part of the wording, not a name.
            let stops = [(NavigationTurnKindV1.arriveAtDroppedPin, NavigationInstructionTemplateV1.placeDroppedPin),
                         (.arriveAtCurrentLocation, .placeCurrentLocation)].map { kind, name in
                (NavigationInstructionWriterV1.text(.arriveAt, in: english, [
                    "place": NavigationInstructionTemplatesV1.text(name, in: english)
                ]), [String](), kind)
            }
            let wordings = templateKinds.map { template, kind in
                (NavigationInstructionTemplatesV1.text(template, in: english), template.placeholders, kind)
            } + stops
            // Read the same two forms the writer uses. Include the name
            // in the existing quoted-name and sign-destination grammar.
            var forms = wordings.map { ($0.0, $0.1, $0.2, false) }
            for (action, fields, kind) in wordings where fields.isEmpty && kind.canStayOnStreet {
                let named = NavigationInstructionWriterV1.stayOnRoad(action, street: "{street}", in: english)
                let unnamed = NavigationInstructionWriterV1.stayOnRoad(action, street: nil, in: english)
                forms.append((named, ["street"], kind, true))
                forms.append((unnamed, [], kind, true))
            }
            return forms.map { text, placeholders, kind, staysOnStreet in
                var expression = NSRegularExpression.escapedPattern(for: text)
                var literal = text
                var fields: [(String.Index, String)] = []
                for field in placeholders {
                    let group = switch field {
                    case "exit": "(" + exits.joined(separator: "|") + ")"
                    case "heading": "(" + headings.joined(separator: "|") + ")"
                    default: name
                    }
                    expression = expression.replacingOccurrences(of: "\\{\(field)\\}", with: group)
                    if let range = text.range(of: "{\(field)}") { fields.append((range.lowerBound, field)) }
                    literal = literal.replacingOccurrences(of: "{\(field)}", with: "")
                }
                return Pattern(
                    kind: kind,
                    staysOnStreet: staysOnStreet,
                    // swiftlint:disable:next force_try
                    expression: try! NSRegularExpression(pattern: "^" + expression + "(?:" + toward + ")?$"),
                    fields: fields.sorted { $0.0 < $1.0 }.map(\.1),
                    literalLength: literal.count,
                    prefix: String(text.prefix { $0 != "{" }),
                    quoted: quoted
                )
            }
            .sorted { ($0.fields.isEmpty ? 1 : 0, $0.literalLength) > ($1.fields.isEmpty ? 1 : 0, $1.literalLength) }
        }
        return forms(quoted: true) + forms(quoted: false)
    }()

    private static func templateTurn(_ sentence: String) -> NavigationTurnV1? {
        let english = NavigationInstructionLanguageV1.english
        var text = sentence
        var walkBefore: Double?
        var walkAfter: Double?
        var crosswalk = false
        let joiner = NavigationInstructionWriterV1.text(.sentences, in: english, ["first": "", "second": ""])
        let notice = NavigationInstructionTemplatesV1.text(.walkNotice, in: english)
            .replacingOccurrences(of: "{distance}", with: "")
        if text.hasPrefix(notice), let end = text.range(of: joiner),
           let meters = meters(in: String(text[text.index(text.startIndex, offsetBy: notice.count)..<end.lowerBound])) {
            walkBefore = meters
            text = String(text[end.upperBound...])
        }
        let crossing = NavigationInstructionTemplatesV1.text(.useCrosswalk, in: english) + joiner
        if text.hasPrefix(crossing) {
            crosswalk = true
            text = String(text.dropFirst(crossing.count))
        }
        if let start = text.range(of: joiner + notice, options: .backwards),
           let meters = meters(in: String(text[start.upperBound...])) {
            walkAfter = meters
            text = String(text[..<start.lowerBound])
        }
        let range = NSRange(text.startIndex..., in: text)
        // A plain sentence that ends in a period is the route service's or
        // an earlier app version's: the writer quotes a name ending in one.
        // A remaining notice has an unreadable distance. The writer
        // quotes any literal name that contains this sentence boundary.
        let plainAllowed = !sentence.hasSuffix(".") && !text.contains(joiner + notice)
        for pattern in patterns where (pattern.quoted || plainAllowed) && text.hasPrefix(pattern.prefix) {
            guard let match = pattern.expression.firstMatch(in: text, range: range) else { continue }
            func group(_ index: Int) -> String? {
                guard let found = Range(match.range(at: index), in: text) else { return nil }
                let value = String(text[found])
                return pattern.quoted ? value.replacingOccurrences(of: "\"\"", with: "\"") : value
            }
            var values: [String: String] = [:]
            for (index, name) in pattern.fields.enumerated() { values[name] = group(index + 1) }
            var kind = pattern.kind
            var place = values["place"]
            // A quoted name is the name, even "Dropped Pin" or "Destination".
            // Apple Maps' "Arrive at destination", as an earlier app saved it.
            if kind == .arriveAt, !pattern.quoted, let name = place,
               ["destination", "your destination"].contains(name.lowercased()) {
                kind = .arrive
                place = nil
            }
            return NavigationTurnV1(
                kind: kind,
                street: values["street"],
                staysOnStreet: pattern.staysOnStreet,
                exit: values["exit"].flatMap { word in
                    NavigationTurnV1.exitRange.first {
                        NavigationInstructionTemplatesV1.exitOrdinal($0, in: english) == word
                    }
                },
                place: place,
                heading: values["heading"].flatMap(NavigationCompassHeadingV1.init(english:)),
                toward: group(pattern.fields.count + 1),
                usesCrosswalk: crosswalk,
                walkBeforeMeters: walkBefore,
                walkAfterMeters: walkAfter
            )
        }
        return nil
    }

    // MARK: Other English

    /// A sentence the route service, Apple Maps or an earlier app version
    /// wrote, with `maneuver` as its arrow.
    static func providerTurn(fromEnglish instruction: String, maneuver: ManeuverV1) -> NavigationTurnV1 {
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
        // An unreadable notice stays with the saved instruction. Do this
        // before taking a street or a destination out of the sentence.
        if text.contains(". " + walkPrefix) || (text.hasPrefix(walkPrefix) && text.contains(". ")) {
            return NavigationTurnV1(kind: NavigationTurnKindV1(maneuver: maneuver), verbatim: instruction)
        }
        var bare = command(inEnglish: text.trimmingCharacters(in: CharacterSet(charactersIn: ". ")))
        var crosswalk = false
        // Apple Maps: "Use the crosswalk and take a sharp left turn onto X".
        if let range = bare.range(of: "use the crosswalk and ", options: [.anchored, .caseInsensitive]) {
            crosswalk = true
            bare = String(bare[range.upperBound...])
            bare = bare.prefix(1).uppercased() + bare.dropFirst()
        }
        // "Bear right toward Lisbon", "Head north on Main Street toward Elm Street".
        var toward: String?
        if let range = bare.range(of: " toward ", options: .backwards),
           let name = NavigationTurnV1.name(String(bare[range.upperBound...])),
           name.first?.isLowercase == false {
            toward = name
            bare = String(bare[..<range.lowerBound])
        }
        func make(
            _ kind: NavigationTurnKindV1, street: String? = nil, exit: Int? = nil, place: String? = nil,
            heading: NavigationCompassHeadingV1? = nil
        ) -> NavigationTurnV1 {
            // Match the wording immediately before the parsed name. A
            // street called “Way to Stay On Main” does not change the turn.
            let stays = street.map { bare.lowercased().hasSuffix(" to stay on " + $0.lowercased()) } ?? false
            return NavigationTurnV1(kind: kind, street: street, staysOnStreet: stays,
                                    exit: exit, place: place, heading: heading, toward: toward,
                                    usesCrosswalk: crosswalk, walkBeforeMeters: walkBefore, walkAfterMeters: walkAfter)
        }
        let lower = bare.lowercased()
        let wording = Self.wording(inEnglish: bare).lowercased()
        switch bare {
        case NavigationInstructionTemplatesV1.text(.rejoinRoute, in: .english): return make(.rejoinRoute)
        case NavigationInstructionTemplatesV1.text(.followGPXRoute, in: .english): return make(.followGPXRoute)
        case NavigationInstructionTemplatesV1.text(.followStravaRoute, in: .english): return make(.followStravaRoute)
        default: break
        }
        if let place = remainder(of: bare, after: "Continue to ") {
            return make(.continueTo, place: place)
        }
        if wording.contains("destination is on the left") || wording.contains("destination is on your left") ||
            wording.contains("destination will be on the left") || wording.contains("destination will be on your left") {
            return make(.arriveLeft)
        }
        if wording.contains("destination is on the right") || wording.contains("destination is on your right") ||
            wording.contains("destination will be on the right") || wording.contains("destination will be on your right") {
            return make(.arriveRight)
        }
        if let place = remainder(of: bare, after: "Arrive at ") {
            switch place {
            case NavigationInstructionTemplatesV1.text(.placeDroppedPin, in: .english): return make(.arriveAtDroppedPin)
            case NavigationInstructionTemplatesV1.text(.placeCurrentLocation, in: .english):
                return make(.arriveAtCurrentLocation)
            default:
                let generic = ["destination", "the destination", "your destination"]
                return generic.contains(place.lowercased()) ? make(.arrive) : make(.arriveAt, place: place)
            }
        }
        if maneuver == .arrive { return make(.arrive) }
        let street = street(inEnglish: bare)
        // "Head north on Main Street", "Bike south", "Walk east on the path".
        let words = lower.split(separator: " ", maxSplits: 2)
        if words.count >= 2, ["head", "bike", "walk", "drive", "go", "ride"].contains(String(words[0])),
           let heading = NavigationCompassHeadingV1(english: String(words[1])) {
            return make(words[0] == "walk" ? .walk : .depart, street: street, heading: heading)
        }
        // "Take the ferry to Central Pier", "Take the Cacilhas – Cais do Sodré Ferry".
        if lower.hasPrefix("take the "), wording.contains("ferry") {
            if let place = remainder(of: bare, after: "Take the ferry to ") { return make(.ferry, place: place) }
            let name = NavigationTurnV1.name(String(bare.dropFirst("Take the ".count)))
            return make(.ferry, street: lower == "take the ferry" ? nil : name)
        }
        if lower.hasPrefix("merge") { return make(.merge, street: street) }
        // "Make a U-turn onto Main Street"; "Make a U-turn at Midsummer
        // Boulevard" turns back at a crossing street and stays on the road.
        if wording.contains("u-turn") || wording.contains("u turn") ||
            MapKitStepLanguageV1.kind(fromWording: wording) == .uTurn {
            if let street { return make(.uTurn, street: street) }
            let at = bare.range(of: " at ", options: .backwards).flatMap {
                NavigationTurnV1.name(String(bare[$0.upperBound...]))
            }.flatMap { $0.first?.isLowercase == false ? $0 : nil }
            return make(.uTurn, place: at)
        }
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
            return make(wording.contains("keep left") ? .keepLeft : .bearLeft, street: street)
        case .slightRight:
            return make(wording.contains("keep right") ? .keepRight : .bearRight, street: street)
        case .straight, .unknown:
            if wording.contains("exit the roundabout") { return make(.exitRoundabout, street: street) }
            if wording.contains("ferry") { return make(.ferry, street: street) }
            if wording.hasPrefix("start") || wording.hasPrefix("head ") { return make(.depart, street: street) }
            return make(.straight, street: street)
        default:
            return make(NavigationTurnKindV1(maneuver: maneuver), street: street)
        }
    }

    private static let englishActions: Set<String> = [
        "turn", "take", "continue", "keep", "merge", "make", "head", "bike", "walk", "start", "bear",
        "use", "proceed", "exit", "enter", "arrive", "go", "ride", "drive", "slight", "sharp", "stay"
    ]

    private static func firstWord(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces).prefix { $0.isLetter }.lowercased()
    }

    static func isEnglish(_ instruction: String) -> Bool {
        let first = firstWord(instruction)
        if englishActions.contains(first) || ["at", "the", "your", "you"].contains(first) {
            return true
        }
        if first == "on" {
            let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            return command(inEnglish: trimmed) != trimmed
        }
        return false
    }

    /// A location can come before the action and contain commas, numbers,
    /// or words such as “Left”, “Ferry”, “on” and “toward”. Strip that
    /// clause before reading *either* the action or its names. A generic
    /// roundabout is part of the action and carries the exit number.
    private static func command(inEnglish text: String) -> String {
        if let at = text.range(of: "At ", options: [.anchored, .caseInsensitive]) {
            for comma in text.indices where text[comma] == "," {
                let rest = text[text.index(after: comma)...].trimmingCharacters(in: .whitespaces)
                guard englishActions.contains(firstWord(rest)) else { continue }
                let junction = text[at.upperBound..<comma].lowercased().split(separator: " ")
                    .drop(while: { ["a", "the", "next", "this"].contains($0) ||
                        englishOrdinals.contains(String($0)) || numericOrdinals.contains(String($0)) })
                    .joined(separator: " ")
                if ["roundabout", "mini-roundabout", "mini roundabout", "traffic circle", "rotary"].contains(junction) {
                    return text
                }
                return rest.prefix(1).uppercased() + rest.dropFirst()
            }
            return text
        }
        if text.range(of: "On ", options: [.anchored, .caseInsensitive]) != nil {
            for comma in text.indices where text[comma] == "," {
                let rest = text[text.index(after: comma)...].trimmingCharacters(in: .whitespaces)
                guard englishActions.contains(firstWord(rest)) else { continue }
                return rest.prefix(1).uppercased() + rest.dropFirst()
            }
        }
        return text
    }

    /// Maneuver words without the named road, crossing or sign. Keep
    /// generic directions such as “at the roundabout” and “on your left”.
    static func wording(inEnglish instruction: String) -> String {
        let text = command(inEnglish: instruction.trimmingCharacters(in: .whitespacesAndNewlines))
        let markers = [" onto ", " to stay on ", " on ", " at ", " toward ", " to "]
        var cut = text.endIndex
        for marker in markers {
            var start = text.startIndex
            while let range = text.range(of: marker, options: .caseInsensitive, range: start..<text.endIndex) {
                // These connectors introduce a road or a sign even when
                // its name begins with “the” or a lowercase particle.
                let namesWay = [" onto ", " to stay on ", " toward "].contains(marker)
                if range.lowerBound < cut, let first = text[range.upperBound...].first,
                   !first.isWhitespace, namesWay || !first.isLowercase {
                    cut = range.lowerBound
                    break
                }
                start = text.index(after: range.lowerBound)
            }
        }
        return String(text[..<cut])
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

    private static let numericOrdinals = [
        "1st", "2nd", "3rd", "4th", "5th", "6th", "7th", "8th", "9th", "10th"
    ]

    /// "take the 2nd exit", "take the second exit".
    static func roundaboutExit(inEnglish text: String) -> Int? {
        let lower = text.lowercased()
        for number in NavigationTurnV1.exitRange {
            if lower.contains(" \(numericOrdinals[number - 1]) exit") ||
                lower.contains(" \(englishOrdinals[number - 1]) exit") {
                return number
            }
        }
        return nil
    }

    private static func remainder(of text: String, after prefix: String) -> String? {
        guard text.hasPrefix(prefix) else { return nil }
        return NavigationTurnV1.name(String(text.dropFirst(prefix.count)))
    }

    /// "Walk your bike 200 m." as the app wrote it before steps were written
    /// from the templates.
    private static let walkPrefix = "Walk your bike "

    private static func leadingWalkNotice(in text: String) -> (Double, String)? {
        guard text.hasPrefix(walkPrefix), let end = text.range(of: ". ") else { return nil }
        guard let meters = meters(in: String(text[text.index(text.startIndex, offsetBy: walkPrefix.count)..<end.lowerBound])) else {
            return nil
        }
        return (meters, String(text[end.upperBound...]))
    }

    private static func trailingWalkNotice(in text: String) -> (Double, String)? {
        guard let start = text.range(of: " " + walkPrefix, options: .backwards) else { return nil }
        var length = text[start.upperBound...]
        if length.hasSuffix(".") { length = length.dropLast() }
        guard let meters = meters(in: String(length)) else { return nil }
        return (meters, String(text[..<start.lowerBound]))
    }

    /// Older writers rounded a few metres to "0 m" or "0 ft". Keep
    /// that notice at one displayed unit. The original length was lost.
    private static func meters(in length: String) -> Double? {
        let parts = length.split(separator: " ")
        guard parts.count == 2,
              let value = Double(parts[0].replacingOccurrences(of: ",", with: ".")),
              value.isFinite, value >= 0 else { return nil }
        let meters: Double
        switch parts[1] {
        case "m": meters = value == 0 ? 1 : value
        case "km": meters = value * 1_000
        case "ft": meters = (value == 0 ? 1 : value) / 3.280_839_895
        case "mi": meters = value * 1_609.344
        default: return nil
        }
        return NavigationTurnV1.validWalkMeters(meters) ? meters : nil
    }
}
