import Foundation

/// MapKit writes route steps in the phone's system language, and
/// `MKDirections.Request` has no way to ask for another one. So the app
/// reads each step's data out of MapKit's wording, in English, the app's
/// other languages, Japanese and Korean, and writes the sentence itself
/// from its templates (`NavigationInstructionWriterV1`) in whichever
/// language the reader needs.
///
/// The maneuver comes from the wording, then from the route's own turn
/// angle where the wording is unknown; the street is the name the step
/// leads onto. Apple Maps has no street or exit fields, so this reader is
/// the only source of a MapKit step's data.
nonisolated enum MapKitStepLanguageV1 {
    static func normalized(
        _ steps: [NavigationRouteStepV1],
        points: [RouteCoordinateV1]
    ) -> [NavigationRouteStepV1] {
        // A lone step is made from the route's name when MapKit gave no
        // steps: the rider follows that road to the end. It is a name, even
        // one with a maneuver's word in it ("Straight Road", "Rotary Way",
        // "Keep Right Lane"); only English instruction syntax, a leading
        // verb and then nothing or a lowercase word ("Continue", "Continue
        // on Main Street"), is read as a step.
        if steps.count == 1, let step = steps.first {
            let text = step.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = text.split(separator: " ", maxSplits: 2)
            let isSentence = NavigationTurnReaderV1.isEnglish(text) &&
                (words.count == 1 || words[1].first?.isLowercase == true)
            return [NavigationRouteStepV1(
                id: step.id,
                geometryStartIndex: step.geometryStartIndex,
                geometryEndIndex: step.geometryEndIndex,
                turn: isSentence
                    ? turn(from: text, isFirstStep: false, isLastStep: false, turnDegrees: nil)
                    : NavigationTurnV1(kind: .straight, street: text),
                distanceMeters: step.distanceMeters
            )]
        }
        let lastIndex = steps.count - 1
        return steps.enumerated().map { index, step in
            NavigationRouteStepV1(
                id: step.id,
                geometryStartIndex: step.geometryStartIndex,
                geometryEndIndex: step.geometryEndIndex,
                turn: turn(
                    from: step.instruction,
                    isFirstStep: index == 0,
                    isLastStep: index == lastIndex,
                    turnDegrees: turnDegrees(at: step.geometryEndIndex, in: points)
                ),
                distanceMeters: step.distanceMeters
            )
        }
    }

    /// One MapKit step's data. A route's last step is always the arrival.
    static func turn(
        from instruction: String,
        isFirstStep: Bool,
        isLastStep: Bool,
        turnDegrees: Double?
    ) -> NavigationTurnV1 {
        let street = streetName(in: instruction)
        // The maneuver ignores only a real name: a rejected place such as
        // "el paso de peatones y realiza un cambio de sentido" carries the
        // turn, and an English word in a name ("the Magic Roundabout",
        // "Continue on Left Bank Road", "Keep right to stay on Rotary
        // Drive") cannot decide it.
        var wording = removing(street, from: instruction)
        if NavigationTurnReaderV1.isEnglish(instruction) {
            wording = NavigationTurnReaderV1.wording(inEnglish: wording)
        }
        var kind: NavigationTurnKindV1
        if isLastStep {
            // "The destination is on your left", "目的地は右側".
            switch turnDirection(fromWording: wording) {
            case .left?, .slightLeft?, .sharpLeft?: kind = .arriveLeft
            case .right?, .slightRight?, .sharpRight?: kind = .arriveRight
            default: kind = .arrive
            }
        } else if let worded = Self.kind(fromWording: wording) {
            kind = worded
        } else if let turnDegrees {
            kind = NavigationTurnKindV1(maneuver: maneuver(forTurnDegrees: turnDegrees))
        } else {
            kind = .straight
        }
        var exit: Int?
        if kind == .roundabout {
            exit = roundaboutExit(in: wording)
            if exit == nil {
                switch turnDirection(fromWording: wording) {
                case .straight?: kind = .roundaboutStraight
                case .left?, .slightLeft?, .sharpLeft?: kind = .roundaboutLeft
                case .right?, .slightRight?, .sharpRight?: kind = .roundaboutRight
                default: break
                }
            }
        }
        // Apple Maps' English is read like the route service's: the street
        // a continue is on, a heading, a sign's destination, a ferry's
        // destination, a merge, the street of a U-turn and a crossing.
        if NavigationTurnReaderV1.isEnglish(instruction), !isLastStep {
            var read = NavigationTurnReaderV1.providerTurn(fromEnglish: instruction, maneuver: kind.maneuver)
            if isFirstStep, read.kind == .straight { read.kind = .depart }
            return read
        }
        if isFirstStep, kind == .straight { kind = .depart }
        return NavigationTurnV1(kind: kind, street: street, exit: exit)
    }

    /// A step an earlier app version saved in Apple Maps' wording in the
    /// phone's language, before steps were stored as English from the
    /// templates. nil when the wording names no maneuver, or when it names
    /// something this reader cannot place ("Gire a la izquierda en Calle
    /// Mayor"): the sentence is then kept as it is rather than lose the name.
    static func savedTurn(
        from instruction: String,
        maneuver: ManeuverV1,
        isFirstStep: Bool
    ) -> NavigationTurnV1? {
        let street = streetName(in: instruction)
        var wording = removing(street, from: instruction)
        if NavigationTurnReaderV1.isEnglish(instruction) {
            wording = NavigationTurnReaderV1.wording(inEnglish: wording)
        }
        guard kind(fromWording: wording) != nil else { return nil }
        if street == nil, wording.dropFirst().contains(where: \.isUppercase) { return nil }
        return turn(from: instruction, isFirstStep: isFirstStep, isLastStep: maneuver == .arrive, turnDegrees: nil)
    }

    private static func removing(_ part: String?, from text: String) -> String {
        guard let part, let range = text.range(of: part, options: .backwards) else { return text }
        var result = text
        result.removeSubrange(range)
        return result
    }

    // MARK: Maneuver from wording

    /// The first rule that matches wins, so the sharper or slighter turns
    /// come before the plain one that their wording also contains.
    private static let wordingRules: [(NavigationTurnKindV1, [String])] = [
        (.uTurn, [
            "u-turn", "u turn", "cambio de sentido", "media vuelta", "demi-tour", "wenden",
            "inversione a u", "掉头", "掉頭", "调头", "調頭", "迴轉", "回转", "uターン",
            "유턴"
        ]),
        (.roundabout, [
            "roundabout", "traffic circle", "rotary", "rotonda", "glorieta", "rond-point", "kreisverkehr", "kreisel",
            "rotatoria", "环岛", "環島", "圓環", "迴旋處", "转盘", "轉盤", "環状交差点",
            "ロータリー", "회전교차로", "로터리"
        ]),
        (.arrive, [
            "arrive", "arrived", "destino", "has llegado", "destination", "arrivé", "arrivée",
            "arriverez", "ziel", "ankunft", "destinazione", "目的地", "到达",
            "到達", "抵达", "抵達", "到着", "도착"
        ]),
        (.bearLeft, [
            "slight left", "bear left", "curva abierta a la izquierda", "ligeramente a la izquierda",
            "légèrement à gauche", "halb links", "leicht links",
            "leggermente a sinistra", "稍向左", "稍微向左", "向左前方", "微向左",
            "斜め左", "완만히 좌회전"
        ]),
        (.sharpLeft, [
            "sharp left", "curva cerrada a la izquierda", "fuertemente a la izquierda",
            "fortement à gauche", "serré à gauche", "scharf links",
            "tutto a sinistra", "向左急转", "向左急轉", "急左", "急な左", "大きく左",
            "급좌회전", "급격히 좌회전"
        ]),
        (.keepLeft, [
            "keep left", "mantente a la izquierda", "restez à gauche", "links halten",
            "mantieni la sinistra", "靠左"
        ]),
        (.left, [
            "left", "izquierda", "gauche", "links", "sinistra", "左转", "左轉",
            "向左", "左方向", "左折", "좌회전", "왼쪽"
        ]),
        (.bearRight, [
            "slight right", "bear right", "curva abierta a la derecha", "ligeramente a la derecha",
            "légèrement à droite", "halb rechts", "leicht rechts",
            "leggermente a destra", "稍向右", "稍微向右", "向右前方", "微向右",
            "斜め右", "완만히 우회전"
        ]),
        (.sharpRight, [
            "sharp right", "curva cerrada a la derecha", "fuertemente a la derecha",
            "fortement à droite", "serré à droite", "scharf rechts",
            "tutto a destra", "向右急转", "向右急轉", "急右", "急な右", "大きく右",
            "급우회전", "급격히 우회전"
        ]),
        (.keepRight, [
            "keep right", "mantente a la derecha", "restez à droite", "rechts halten",
            "mantieni la destra", "靠右"
        ]),
        (.right, [
            "right", "derecha", "droite", "rechts", "destra", "右转", "右轉", "向右",
            "右方向", "右折", "우회전", "오른쪽"
        ]),
        (.straight, [
            "continue", "start", "head", "straight", "proceed", "continúa", "sigue", "recto", "inicia", "continuez", "tout droit",
            "traversez", "départ", "weiter", "geradeaus", "starten",
            "continua", "dritto", "prosegui", "parti", "继续", "繼續", "直行",
            "出发", "出發", "前进", "前進", "このまま", "直進", "出発", "進む", "계속",
            "직진", "출발"
        ])
    ]

    static func kind(fromWording text: String) -> NavigationTurnKindV1? {
        let lowercased = text.lowercased()
        for (kind, phrases) in wordingRules
        where phrases.contains(where: { contains(lowercased, phrase: $0) }) {
            return kind
        }
        return nil
    }

    /// The arrow MapKit's wording names, for the reader's tests.
    static func maneuver(fromWording text: String) -> ManeuverV1? {
        kind(fromWording: text)?.maneuver
    }

    /// The direction inside a roundabout step ("En la rotonda, gira a la
    /// izquierda", "Am Kreisverkehr weiter geradeaus").
    static func turnDirection(fromWording text: String) -> ManeuverV1? {
        let lowercased = text.lowercased()
        let directions: Set<NavigationTurnKindV1> = [
            .bearLeft, .sharpLeft, .keepLeft, .left, .bearRight, .sharpRight, .keepRight, .right, .straight
        ]
        for (kind, phrases) in wordingRules where directions.contains(kind) &&
            phrases.contains(where: { contains(lowercased, phrase: $0) }) {
            return kind.maneuver
        }
        return nil
    }

    private static let ordinalWords: [Int: [String]] = [
        1: ["first", "1st", "primera", "première", "ersten", "erste", "prima", "첫 번째"],
        2: ["second", "2nd", "segunda", "deuxième", "zweiten", "zweite", "seconda", "두 번째"],
        3: ["third", "3rd", "tercera", "troisième", "dritten", "dritte", "terza", "세 번째"],
        4: ["fourth", "4th", "cuarta", "quatrième", "vierten", "vierte", "quarta", "네 번째"],
        5: ["fifth", "5th", "quinta", "cinquième", "fünften", "fünfte", "다섯 번째"],
        6: ["sixth", "6th", "sexta", "sixième", "sechsten", "sechste", "sesta", "여섯 번째"],
        7: ["seventh", "7th", "séptima", "septième", "siebten", "siebte", "settima", "일곱 번째"],
        8: ["eighth", "8th", "octava", "huitième", "achten", "achte", "ottava", "여덟 번째"],
        9: ["ninth", "9th", "novena", "neuvième", "neunten", "neunte", "nona", "아홉 번째"],
        10: ["tenth", "10th", "décima", "dixième", "zehnten", "zehnte", "decima", "열 번째"]
    ]

    /// The exit a roundabout step names: "la segunda salida", "der zweiten
    /// Ausfahrt", "第2个出口", "2番目の出口", "두 번째 출구".
    static func roundaboutExit(in text: String) -> Int? {
        let lowercased = text.lowercased()
        for number in (1...10).reversed() where ["第\(number)个", "第\(number)個", "\(number)番目"]
            .contains(where: lowercased.contains) {
            return number
        }
        for (number, words) in ordinalWords.sorted(by: { $0.key < $1.key })
        where words.contains(where: { contains(lowercased, phrase: $0) }) {
            return number
        }
        return nil
    }

    /// Latin phrases must stand as whole words ("links" is not "Linkstraße");
    /// Chinese has no word spaces, so its phrases match anywhere.
    private static func contains(_ text: String, phrase: String) -> Bool {
        guard phrase.unicodeScalars.allSatisfy({ $0.value < 0x2E80 }) else {
            return text.contains(phrase)
        }
        var searchStart = text.startIndex
        while let range = text.range(of: phrase, range: searchStart..<text.endIndex) {
            let before = range.lowerBound == text.startIndex
                ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            if before?.isLetter != true, after?.isLetter != true { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    // MARK: Maneuver from geometry

    /// The turn at a step's end, where MapKit puts the step's maneuver, in
    /// degrees clockwise (right turns positive). Each side is measured over
    /// about 20 m so a short kink at the junction cannot decide it.
    static func turnDegrees(
        at index: Int,
        in points: [RouteCoordinateV1],
        window: Double = 20
    ) -> Double? {
        guard index > 0, index < points.count - 1 else { return nil }
        let junction = points[index]
        var before = index - 1
        while before > 0,
              NavigationGeometryV1.distance(from: points[before], to: junction) < window {
            before -= 1
        }
        var after = index + 1
        while after < points.count - 1,
              NavigationGeometryV1.distance(from: junction, to: points[after]) < window {
            after += 1
        }
        guard NavigationGeometryV1.distance(from: points[before], to: junction) > 2,
              NavigationGeometryV1.distance(from: junction, to: points[after]) > 2 else {
            return nil
        }
        let turn = bearing(from: junction, to: points[after]) -
            bearing(from: points[before], to: junction)
        let normalized = (turn + 540).truncatingRemainder(dividingBy: 360) - 180
        return normalized == -180 ? 180 : normalized
    }

    static func maneuver(forTurnDegrees degrees: Double) -> ManeuverV1 {
        let magnitude = abs(degrees)
        let isRight = degrees > 0
        switch magnitude {
        case ..<20: return .straight
        case ..<50: return isRight ? .slightRight : .slightLeft
        case ..<135: return isRight ? .right : .left
        case ..<170: return isRight ? .sharpRight : .sharpLeft
        default: return .uTurn
        }
    }

    private static func bearing(from start: RouteCoordinateV1, to end: RouteCoordinateV1) -> Double {
        let lat1 = start.latitude * .pi / 180
        let lat2 = end.latitude * .pi / 180
        let deltaLon = (end.longitude - start.longitude) * .pi / 180
        let y = sin(deltaLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(deltaLon)
        return atan2(y, x) * 180 / .pi
    }

    // MARK: Street names

    private static let genericWays: Set<String> = [
        "道路", "小道", "步道", "橋樑", "桥梁", "天桥", "天橋", "人行道",
        "自行车道", "自行車道", "遊歩道", "歩道", "橋", "도로", "다리", "길"
    ]

    /// The street a step leads onto, from MapKit's wording in the app's
    /// languages and in Japanese and Korean: "… onto X", "… por X", "… sur X", "… auf X",
    /// "… su X", "…进入X", "从X出发", "繼續往X前進", "Xを左方向", "X(으)로 좌회전"
    /// and the first step's "Inicia en X" forms.
    /// Generic ways ("la carretera", "道路") are not names and return nil.
    static func streetName(in instruction: String) -> String? {
        guard let name = streetCandidate(in: instruction),
              let first = name.first,
              !first.isLowercase,
              !genericWays.contains(name) else {
            return nil
        }
        return name
    }

    /// Where a step names its street, before deciding whether it is a name.
    static func streetCandidate(in instruction: String) -> String? {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate: Substring?
        if let range = text.range(of: "进入", options: .backwards) ??
            text.range(of: "進入", options: .backwards) {
            candidate = text[range.upperBound...]
        } else if let name = between(text, ["从", "從"], ["出发", "出發"]) ??
            between(text, ["继续往", "繼續往", "往"], ["前进", "前進"]) {
            candidate = name
        } else if let name = before(
            text,
            ["(으)로 ", "에서 출발", "を出発", "を左", "を右", "を斜め", "に進む", "へ"]
        ) {
            candidate = name
        } else if let range = [" onto ", " por ", " sur ", " auf ", " su "]
            .compactMap({ text.range(of: $0, options: [.backwards, .caseInsensitive]) })
            .max(by: { $0.lowerBound < $1.lowerBound }) {
            candidate = text[range.upperBound...]
        } else if let prefix = ["Start on ", "Inicia en ", "Départ ", "Starten auf ", "Parti da "]
            .first(where: { text.range(of: $0, options: [.anchored, .caseInsensitive]) != nil }) {
            candidate = text.dropFirst(prefix.count)
        }
        guard var candidate else { return nil }
        candidate = withoutHeading(candidate)
        for verb in [" verlassen", " abbiegen", " einbiegen", " fahren"] where candidate.hasSuffix(verb) {
            candidate = candidate.dropLast(verb.count)
        }
        let name = candidate.trimmingCharacters(
            in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;:，。、"))
        )
        return name.isEmpty ? nil : name
    }

    /// Drops a "toward …" tail: "… en dirección a Marlborough", "… Richtung
    /// Marlborough", "…，朝Marlborough前進", "…（Marlborough方面）".
    private static func withoutHeading(_ text: Substring) -> Substring {
        let headings = [" en dirección a ", " vers ", " Richtung ", " verso ", " toward ", "，", "（", " ("]
        guard let cut = headings.compactMap({ text.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else {
            return text
        }
        return text[..<cut.lowerBound]
    }

    /// Japanese and Korean put the street before the verb. The name starts
    /// after the previous clause ("…そして", "…して", "그리고 …").
    private static let clauseEnds = [
        "そして", "このまま", "して", "出て", "方向", "で", "を", "。", "、", "그리고 ", "에서 ",
        "나가서 ", "방면 "
    ]

    private static func before(_ text: String, _ markers: [String]) -> Substring? {
        for marker in markers {
            guard let range = text.range(of: marker), range.lowerBound > text.startIndex else {
                continue
            }
            var name = withoutHeading(text[..<range.lowerBound])
            if let clause = clauseEnds
                .compactMap({ name.range(of: $0, options: .backwards) })
                .max(by: { $0.upperBound < $1.upperBound }) {
                name = name[clause.upperBound...]
            }
            return name
        }
        return nil
    }

    private static func between(
        _ text: String,
        _ openings: [String],
        _ closings: [String]
    ) -> Substring? {
        for opening in openings {
            guard let open = text.range(of: opening) else { continue }
            for closing in closings {
                if let close = text.range(of: closing, range: open.upperBound..<text.endIndex),
                   open.upperBound < close.lowerBound {
                    return text[open.upperBound..<close.lowerBound]
                }
            }
        }
        return nil
    }
}
