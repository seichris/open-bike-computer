import Foundation

/// MapKit steps arrive in the phone's system language. The wording below was
/// captured from `MKDirections` (cycling, Milton Keynes, Amsterdam, Taipei and
/// Berlin) with `-AppleLanguages` set to each language on 2026-12-11. Each
/// list is the Milton Keynes route with Berlin's sharp left spliced in.
enum MapKitStepLanguageTests {
    static func run() {
        testEnglishStepsAreReadLikeEveryLanguage()
        testAppLanguagesClassifyLikeEnglish()
        testJapaneseAndKoreanWording()
        testRoundaboutExitsAndDirections()
        testStreetNames()
        testEnglishNamesCannotSupplyDirections()
        testLeadingLocationsKeepTheCommand()
        testTurnAngleFallbackForUnknownWording()
        testLastStepArrivesAndLoneStepIsKept()
        testEnglishWordsInNamesDecideNothing()
        print("MapKit step language tests passed")
    }

    /// A straight west-to-east line, so the geometry never decides a maneuver
    /// unless a test asks it to.
    private static func straightPoints(_ count: Int) -> [RouteCoordinateV1] {
        (0..<count).map { RouteCoordinateV1(latitude: 52.0, longitude: 4.0 + Double($0) * 0.001) }
    }

    private static func steps(_ instructions: [String]) -> [NavigationRouteStepV1] {
        instructions.enumerated().map { index, instruction in
            NavigationRouteStepV1(
                id: UInt32(index + 1),
                geometryStartIndex: index,
                geometryEndIndex: index + 1,
                instruction: instruction,
                maneuver: .unknown,
                distanceMeters: 50
            )
        }
    }

    private static func normalize(_ instructions: [String]) -> [NavigationRouteStepV1] {
        MapKitStepLanguageV1.normalized(
            steps(instructions),
            points: straightPoints(instructions.count + 2)
        )
    }

    // The same Milton Keynes route in every language, from MapKit.
    private static let expected: [ManeuverV1] = [
        .straight, .uTurn, .left, .left, .straight, .right, .roundabout,
        .slightRight, .sharpLeft, .arrive
    ]
    private static let english = [
        "Start on Saxon Gate West",
        "Make a U-turn at Midsummer Boulevard",
        "Turn left onto Avebury Boulevard",
        "Turn left onto the path",
        "Continue onto Falmouth Place",
        "Turn right",
        "At the roundabout, continue straight onto the road",
        "Take a slight right turn onto Pear Tree Lane",
        "Use the crosswalk and take a sharp left turn onto Ebertstraße",
        "Arrive at the destination"
    ]
    private static let translations: [String: [String]] = [
        "es": [
            "Inicia en Saxon Gate West",
            "Realiza un cambio de sentido en Midsummer Boulevard",
            "Gira a la izquierda por Avebury Boulevard",
            "Gira a la izquierda por el camino",
            "Continúa por Falmouth Place",
            "Gira a la derecha",
            "En la rotonda, sigue recto por la carretera",
            "Toma una curva abierta a la derecha por Pear Tree Lane",
            "Cruza por el paso de peatones y toma una curva cerrada a la izquierda por Ebertstraße",
            "Has llegado al destino"
        ],
        "fr": [
            "Départ Saxon Gate West",
            "Faites demi-tour à Midsummer Boulevard",
            "Tournez à gauche sur Avebury Boulevard",
            "Tournez à gauche jusqu’au chemin",
            "Continuez sur Falmouth Place",
            "Tournez à droite",
            "Au rond-point, continuez tout droit jusqu’à la route",
            "Tournez légèrement à droite sur Pear Tree Lane",
            "Empruntez le passage piéton et prenez un virage serré à gauche sur Ebertstraße",
            "Vous arriverez à destination"
        ],
        "de": [
            "Starten auf Saxon Gate West",
            "Bei Midsummer Boulevard wenden",
            "Links abbiegen auf Avebury Boulevard",
            "Links auf den Weg abbiegen",
            "Weiter auf Falmouth Place",
            "Rechts abbiegen",
            "Am Kreisverkehr weiter geradeaus auf die Straße",
            "Halb rechts abbiegen auf Pear Tree Lane",
            "Fußgängerübergang nutzen und scharf links abbiegen auf Ebertstraße",
            "Ankunft am Ziel"
        ],
        "it": [
            "Parti da Saxon Gate West",
            "Effettua un’inversione a U a Midsummer Boulevard",
            "Gira a sinistra su Avebury Boulevard",
            "Gira a sinistra sul percorso",
            "Continua su Falmouth Place",
            "Gira a destra",
            "Alla rotonda, continua dritto sulla strada",
            "Gira leggermente a destra su Pear Tree Lane",
            "Usa il passaggio pedonale e gira tutto a sinistra su Ebertstraße",
            "Destinazione raggiunta"
        ],
        "zh-Hans": [
            "从Saxon Gate West出发",
            "在Midsummer Boulevard掉头",
            "左转进入Avebury Boulevard",
            "左转进入小道",
            "继续前行进入Falmouth Place",
            "右转",
            "在环岛处，继续直行进入道路",
            "稍向右转，进入Pear Tree Lane",
            "走人行横道并向左急转，进入Ebertstraße",
            "到达目的地"
        ],
        "zh-Hant": [
            "從Saxon Gate West出發",
            "在Midsummer Boulevard迴轉",
            "左轉進入Avebury Boulevard",
            "左轉進入步道",
            "繼續往Falmouth Place前進",
            "右轉",
            "在圓環，繼續直行前往道路",
            "稍向右轉進入Pear Tree Lane",
            "使用行人穿越道和向左急轉進入Ebertstraße",
            "抵達目的地"
        ]
    ]

    /// The route as data, the same from MapKit's wording in every language.
    private static let expectedTurns = [
        NavigationTurnV1(kind: .depart, street: "Saxon Gate West"),
        NavigationTurnV1(kind: .uTurn),
        NavigationTurnV1(kind: .left, street: "Avebury Boulevard"),
        NavigationTurnV1(kind: .left),
        NavigationTurnV1(kind: .straight, street: "Falmouth Place"),
        NavigationTurnV1(kind: .right),
        NavigationTurnV1(kind: .roundaboutStraight),
        NavigationTurnV1(kind: .bearRight, street: "Pear Tree Lane"),
        NavigationTurnV1(kind: .sharpLeft, street: "Ebertstraße"),
        NavigationTurnV1(kind: .arrive)
    ]
    /// The English sentences the templates write for that route.
    private static let englishInstructions = [
        "Start on Saxon Gate West",
        "Make a U-turn",
        "Turn left onto Avebury Boulevard",
        "Turn left",
        "Continue onto Falmouth Place",
        "Turn right",
        "At the roundabout, continue straight",
        "Bear right onto Pear Tree Lane",
        "Turn sharp left onto Ebertstraße",
        "Arrive at the destination"
    ]

    /// English is read like the other languages; the stored sentence comes
    /// from the templates, not MapKit's text.
    static func testEnglishStepsAreReadLikeEveryLanguage() {
        let output = normalize(english)
        // English, the language the app asks MapKit for, also keeps the
        // crossing street the U-turn is made at and the crosswalk.
        var englishTurns = expectedTurns
        englishTurns[1].place = "Midsummer Boulevard"
        englishTurns[8].usesCrosswalk = true
        var englishSentences = englishInstructions
        englishSentences[1] = "Make a U-turn at Midsummer Boulevard"
        englishSentences[8] = "Use the crosswalk. Turn sharp left onto Ebertstraße"
        assertEqual(output.map(\.resolvedTurn), englishTurns.map(Optional.some), "English MapKit steps become data")
        assertEqual(output.map(\.maneuver), expected, "English maneuvers")
        assertEqual(output.map(\.instruction), englishSentences, "English sentences from the templates")
        assertEqual(MapKitStepLanguageV1.kind(fromWording: "Continuez sur Falmouth Place"), .straight,
                    "French Continuez reads as continue")
        assertEqual(MapKitStepLanguageV1.kind(fromWording: "Keep left at the fork"), .keepLeft,
                    "English keep left is a fork, not a turn")
        assertEqual(MapKitStepLanguageV1.kind(fromWording: "Bear right"), .bearRight, "English bear right")
        assert(NavigationTurnReaderV1.isEnglish("Turn right onto Grimburgwal"), "English is recognised")
        assert(NavigationTurnReaderV1.isEnglish("On Main St, turn left"),
               "leading English street clause is recognised")
        assert(!NavigationTurnReaderV1.isEnglish("Continuez sur Falmouth Place"),
               "French Continuez is not the English word continue")
        assert(!NavigationTurnReaderV1.isEnglish("Vous arriverez à destination"),
               "a word French shares with English does not make a step English")

        // Terminal vs intermediate arrivals and English maneuver cues (NAV-019).
        for (side, expectedKind) in [("left", NavigationTurnKindV1.arriveLeft), ("right", .arriveRight)] {
            for announcement in [
                "The destination is on your \(side)",
                "The destination will be on the \(side)",
                "Destination will be on the \(side)",
                "Your destination will be on the \(side)"
            ] {
                let terminal = normalize(["Continue on Main St", announcement])
                assertEqual(terminal.map(\.maneuver), [.straight, .arrive],
                            "terminal destination-side announcement arrives: \(announcement)")
                assertEqual(terminal.last?.resolvedTurn, NavigationTurnV1(kind: expectedKind),
                            "terminal destination-side announcement keeps side: \(announcement)")
                assertEqual(terminal.last?.maneuver.deviceIconID, NavigationIconID.straight,
                            "destination-side arrival maps to arrival icon rather than turn: \(announcement)")
                let saved = NavigationTurnReaderV1.turn(fromStored: announcement, maneuver: .arrive)
                assertEqual(saved, NavigationTurnV1(kind: expectedKind),
                            "legacy saved destination-side announcement keeps side: \(announcement)")
            }
        }
        let nonTerminalFutureArrival = normalize(["The destination will be on the left", "Arrive at destination"])
        assert(nonTerminalFutureArrival.first?.maneuver != .arrive,
               "non-terminal future-tense destination text cannot finish navigation early")
        assert(normalize(["Arrive at destination", "Arrive at destination"]).first?.maneuver != .arrive,
               "only a terminal maneuver may finish navigation")
        let mixed = normalize(["Continue on Wright Street", "Turn right onto Left Bank Road",
                               "Turn left onto Destination Drive", "Arrive at destination"])
        assertEqual(mixed.map(\.maneuver), [.straight, .right, .left, .arrive],
                    "street text cannot supply an action or an arrival")
        let navCues: [(String, NavigationTurnV1, ManeuverV1)] = [
            ("Take the exit on the left", .init(kind: .left), .left),
            ("Take the ramp on the right", .init(kind: .right), .right),
            ("Take exit 2 on the right onto Oak St", .init(kind: .right, street: "Oak St"), .right),
            ("Take exit 2 on the left onto Right Ave", .init(kind: .left, street: "Right Ave"), .left),
            ("On Main St, turn left", .init(kind: .left), .left),
            ("On Right Bank Road, turn left", .init(kind: .left), .left),
            ("On Left Bank Road, turn right", .init(kind: .right), .right),
            ("On Left Bank Road, turn right onto Oak St", .init(kind: .right, street: "Oak St"), .right),
            ("Continue on The Left Bank", .init(kind: .straight, street: "The Left Bank"), .straight),
            ("Head north on The Right Way", .init(kind: .depart, street: "The Right Way", heading: .north), .straight),
            ("Continue toward Marlborough, Left Bank", .init(kind: .straight, toward: "Marlborough, Left Bank"), .straight),
            ("Continue onto The Destination Drive", .init(kind: .straight, street: "The Destination Drive"), .straight),
            ("Make uturn when possible", .init(kind: .uTurn), .uTurn)
        ]
        for (cue, expectedTurn, expectedManeuver) in navCues {
            let step = normalize(["Start", cue, "Arrive"])[1]
            assertEqual(step.maneuver, expectedManeuver, "maneuver cue in \(cue)")
            assertEqual(step.resolvedTurn, expectedTurn, "parsed turn in \(cue)")
            let saved = NavigationTurnReaderV1.turn(fromStored: cue, maneuver: expectedManeuver)
            assertEqual(saved, expectedTurn, "legacy saved cue in \(cue)")
        }
    }

    static func testAppLanguagesClassifyLikeEnglish() {
        for (language, instructions) in translations.sorted(by: { $0.key < $1.key }) {
            let output = normalize(instructions)
            assertEqual(output.map(\.maneuver), expected, "\(language) maneuvers match English")
            assertEqual(output.map(\.resolvedTurn), expectedTurns.map(Optional.some),
                        "\(language) steps become the same data")
            assertEqual(output.map(\.instruction), englishInstructions,
                        "\(language) steps store English sentences with their street names")
            assertEqual(output.map(\.id), Array(1...UInt32(instructions.count)),
                        "\(language) steps keep their ids")
            assert(output.allSatisfy { $0.distanceMeters == 50 }, "\(language) steps keep their distances")
        }
    }

    static func testJapaneseAndKoreanWording() {
        let japanese = normalize([
            "Saxon Gate Westを出発",
            "Midsummer BoulevardでUターン",
            "Avebury Boulevardを左方向",
            "遊歩道を左方向",
            "このままFalmouth Placeに進む",
            "右方向",
            "環状交差点でこのまま直進して道路に進む",
            "Pear Tree Laneを斜め右方向",
            "横断歩道を使うそしてebertstraßeを大きく左方向",
            "目的地に到着"
        ])
        assertEqual(japanese.map(\.maneuver), expected, "Japanese maneuvers match English")
        assertEqual(japanese[4].instruction, "Continue onto Falmouth Place",
                    "a Japanese street name starts after このまま")
        let korean = normalize([
            "Saxon Gate West에서 출발",
            "Midsummer Boulevard에서 유턴",
            "Avebury Boulevard(으)로 좌회전",
            "도로로 좌회전",
            "Platz des 18. März(으)로 계속 이동",
            "우회전",
            "회전교차로에서 도로로 계속 직진",
            "Pear Tree Lane(으)로 완만히 우회전",
            "횡단보도를 이용하세요. 그리고 ebertstraße(으)로 급격히 좌회전",
            "목적지에 도착"
        ])
        assertEqual(korean.map(\.maneuver), expected, "Korean maneuvers match English")
        assertEqual(korean[4].instruction, "Continue onto Platz des 18. März",
                    "a street name keeps its full stop")
    }

    /// Swindon's Magic Roundabout and a Milton Keynes roundabout, from MapKit.
    private static let roundabouts: [String: [String]] = [
        "es": [
            "En la rotonda, toma la segunda salida por Saxon Street",
            "En la rotonda, gira a la izquierda por The Magic Roundabout en dirección a Marlborough, Burford",
            "En la rotonda, gira a la derecha por The Magic Roundabout"
        ],
        "fr": [
            "Au rond-point, prenez la deuxième sortie sur Saxon Street",
            "Au rond-point, tournez à gauche sur The Magic Roundabout vers Marlborough, Burford",
            "Au rond-point, tournez à droite sur The Magic Roundabout"
        ],
        "de": [
            "Den Kreisverkehr an der zweiten Ausfahrt auf Saxon Street verlassen",
            "Am Kreisverkehr links abbiegen auf The Magic Roundabout Richtung Marlborough, Burford",
            "Am Kreisverkehr rechts abbiegen auf The Magic Roundabout"
        ],
        "it": [
            "Alla rotonda, prendi la seconda uscita su Saxon Street",
            "Alla rotonda, gira a sinistra su The Magic Roundabout verso Marlborough, Burford",
            "Alla rotonda, gira a destra su The Magic Roundabout"
        ],
        "zh-Hans": [
            "驶出环岛第2个出口，进入Saxon Street",
            "在环岛处，左转，朝Marlborough、Burford方向进入The Magic Roundabout",
            "在环岛处，右转进入The Magic Roundabout"
        ],
        "zh-Hant": [
            "從第2個出口離開圓環，進入Saxon Street",
            "在圓環，左轉進入The Magic Roundabout，朝Marlborough、Burford前進",
            "在圓環，右轉進入The Magic Roundabout"
        ],
        "ja": [
            "環状交差点で2番目の出口を出てSaxon Streetへ",
            "環状交差点で左方向 The Magic Roundabout（Marlborough、Burford方面）へ",
            "環状交差点でthe Magic Roundaboutを右方向"
        ],
        "ko": [
            "회전교차로에서 두 번째 출구로 나가서 Saxon Street(으)로 진입",
            "회전교차로에서 marlborough, Burford 방면 The Magic Roundabout(으)로 좌회전",
            "회전교차로에서 the Magic Roundabout(으)로 우회전"
        ]
    ]

    static func testRoundaboutExitsAndDirections() {
        for (language, wording) in roundabouts.sorted(by: { $0.key < $1.key }) {
            let output = normalize(["Start"] + wording + ["Has llegado al destino"])
            assertEqual(Array(output[1...3].map(\.maneuver)), [.roundabout, .roundabout, .roundabout],
                        "\(language) roundabout steps stay roundabouts")
            assertEqual(output[1].instruction, "At the roundabout, take the second exit onto Saxon Street",
                        "\(language) keeps the roundabout exit")
            assertEqual(output[2].instruction, "At the roundabout, turn left onto The Magic Roundabout",
                        "\(language) keeps the turn inside the roundabout and drops the heading")
            // Japanese and Korean MapKit lowercase this street, so it is not used as a name.
            let rightTurn = ["ja", "ko"].contains(language)
                ? "At the roundabout, turn right"
                : "At the roundabout, turn right onto The Magic Roundabout"
            assertEqual(output[3].instruction, rightTurn, "\(language) keeps a right turn in the roundabout")
        }
        assertEqual(MapKitStepLanguageV1.roundaboutExit(in: "toma la tercera salida"), 3, "Spanish ordinal")
        assertEqual(MapKitStepLanguageV1.roundaboutExit(in: "从第4个出口驶出"), 4, "Chinese ordinal")
        assertEqual(MapKitStepLanguageV1.roundaboutExit(in: "take the 3rd exit"), 3, "English ordinal")
        assertEqual(MapKitStepLanguageV1.roundaboutExit(in: "prendi la decima uscita"), 10, "Italian tenth")
        assertEqual(NavigationInstructionWriterV1.sentence(
                        for: NavigationTurnV1(kind: .roundabout, street: "Drove Road"), in: .english),
                    "At the roundabout, exit onto Drove Road",
                    "a roundabout with no exit or direction never says continue")
    }

    static func testStreetNames() {
        assertEqual(MapKitStepLanguageV1.streetName(
            in: "Cruza por el paso de peatones y gira a la izquierda por Museumbrug"
        ), "Museumbrug", "the last Spanish por names the street")
        assertEqual(MapKitStepLanguageV1.streetName(in: "Sali sulla bici e gira a destra su Via di San Vincenzo Ussani"),
                    "Via di San Vincenzo Ussani", "Italian sulla is not the street marker su")
        assertEqual(MapKitStepLanguageV1.streetName(in: "右轉進入仁愛路四段"), "仁愛路四段",
                    "a Chinese street name is kept as the map wrote it")
        assertEqual(MapKitStepLanguageV1.streetName(in: "Gira a la izquierda por la carretera"), nil,
                    "a generic road is not a street name")
        assertEqual(MapKitStepLanguageV1.streetName(in: "左转进入道路"), nil,
                    "a generic Chinese road is not a street name")
        let righted = normalize(["Inicia en A", "Gira a la izquierda por Right Lane", "Has llegado al destino"])
        assertEqual(righted[1].maneuver, .left, "an English word in the street name does not decide the turn")
        assertEqual(righted[1].instruction, "Turn left onto Right Lane", "the street keeps its English name")
        let crossing = normalize([
            "Inicia en A",
            "Cruza por el paso de peatones y realiza un cambio de sentido",
            "Has llegado al destino"
        ])
        assertEqual(crossing[1].maneuver, .uTurn, "a rejected street place keeps the maneuver it carries")
        assertEqual(MapKitStepLanguageV1.maneuver(fromWording: "Rechts abbiegen auf Linkstraße"), .right,
                    "German links must be a whole word")
    }

    static func testTurnAngleFallbackForUnknownWording() {
        // East, then north: a left turn at index 2.
        let leftTurn = [
            RouteCoordinateV1(latitude: 52.0, longitude: 4.000),
            RouteCoordinateV1(latitude: 52.0, longitude: 4.001),
            RouteCoordinateV1(latitude: 52.0, longitude: 4.002),
            RouteCoordinateV1(latitude: 52.001, longitude: 4.002),
            RouteCoordinateV1(latitude: 52.002, longitude: 4.002)
        ]
        let degrees = MapKitStepLanguageV1.turnDegrees(at: 2, in: leftTurn)
        assert(degrees.map { abs($0 + 90) < 2 } == true, "east then north measures a 90° left turn")
        assertEqual(MapKitStepLanguageV1.turnDegrees(at: 0, in: leftTurn), nil, "no turn at the route start")
        let steps = [
            NavigationRouteStepV1(id: 1, geometryStartIndex: 0, geometryEndIndex: 2,
                                  instruction: "Ruta hap", maneuver: .straight, distanceMeters: 136),
            NavigationRouteStepV1(id: 2, geometryStartIndex: 2, geometryEndIndex: 4,
                                  instruction: "Mbërritje", maneuver: .straight, distanceMeters: 222)
        ]
        let output = MapKitStepLanguageV1.normalized(steps, points: leftTurn)
        assertEqual(output.map(\.maneuver), [.left, .arrive], "unknown wording falls back to the route's turn")
        assertEqual(output.map(\.instruction), ["Turn left", "Arrive at the destination"],
                    "unknown wording still becomes English")
        assertEqual(MapKitStepLanguageV1.maneuver(forTurnDegrees: 10), .straight, "small bends are straight")
        assertEqual(MapKitStepLanguageV1.maneuver(forTurnDegrees: 30), .slightRight, "30° right is slight")
        assertEqual(MapKitStepLanguageV1.maneuver(forTurnDegrees: -150), .sharpLeft, "150° left is sharp")
        assertEqual(MapKitStepLanguageV1.maneuver(forTurnDegrees: 175), .uTurn, "175° is a U-turn")
    }

    static func testEnglishNamesCannotSupplyDirections() {
        let samples: [(String, NavigationTurnV1)] = [
            ("Continue on Left Bank Road", .init(kind: .straight, street: "Left Bank Road")),
            ("Keep right to stay on Rotary Drive", .init(kind: .keepRight, street: "Rotary Drive", staysOnStreet: true)),
            ("Continue on Destination Drive", .init(kind: .straight, street: "Destination Drive")),
            ("Continue toward Roundabout Terrace", .init(kind: .straight, toward: "Roundabout Terrace")),
            ("Turn right onto U-Turn Road", .init(kind: .right, street: "U-Turn Road")),
            ("Turn right onto Left Bank Road toward Rotary Drive",
             .init(kind: .right, street: "Left Bank Road", toward: "Rotary Drive")),
            ("At Left Bank Road, turn right onto Main Street", .init(kind: .right, street: "Main Street")),
            ("At Right Bank Road, turn left onto Main Street", .init(kind: .left, street: "Main Street")),
            ("At the roundabout, take the third exit onto Left Bank Road",
             .init(kind: .roundabout, street: "Left Bank Road", exit: 3)),
            ("Make a U-turn at Left Bank Road", .init(kind: .uTurn, place: "Left Bank Road"))
        ]
        for (instruction, turn) in samples {
            let step = normalize(["Start", instruction, "Arrive"])[1]
            assertEqual(step.maneuver, turn.kind.maneuver, "the arrow comes from the command in \(instruction)")
            assertEqual(step.resolvedTurn, turn, "the saved step keeps the action and names in \(instruction)")
        }
        let at = normalize(["Start", "Turn right at Left Bank Road", "Arrive"])[1]
        assertEqual(at.maneuver, .right, "a landmark at the junction does not set the arrow")
    }

    static func testLeadingLocationsKeepTheCommand() {
        // A leading location must not change either a new step or an older
        // saved instruction. Include names that could contaminate the street,
        // destination, heading or type of maneuver as well as its direction.
        let commands = [
            "Turn right onto Main Street", "Turn right", "Keep right toward Lisbon", "Continue on Main Street",
            "Take the ferry to Central Pier", "Merge onto Main Street", "Head north on Main Street",
            "Continue to Lisbon", "Make a U-turn at Main Street", "Turn right to stay on Main Street"
        ]
        for command in commands {
            let expected = normalize(["Start", command, "Arrive"])[1].resolvedTurn
            for name in ["1 Left Bank Road", "the junction with Left Bank Road", "Avenue, Left Bank",
                         "Centro toward Left Wharf", "Café on Left Bank", "一号 Left Bank Road", "Rotary Drive"] {
                let text = "At \(name), " + command.prefix(1).lowercased() + command.dropFirst()
                let step = normalize(["Start", text, "Arrive"])[1]
                assertEqual(step.resolvedTurn, expected, "a location changes no command in \(text)")
                let saved = NavigationTurnReaderV1.turn(fromStored: text, maneuver: expected.kind.maneuver)
                assertEqual(saved, expected, "a saved location changes no command in \(text)")
            }
        }
        let junctions: [(String, NavigationTurnV1)] = [
            ("At the 2nd roundabout, take the 1st exit onto Main Street",
             .init(kind: .roundabout, street: "Main Street", exit: 1)),
            ("At the 2nd roundabout, continue straight onto Main Street",
             .init(kind: .roundaboutStraight, street: "Main Street")),
            ("At Old Street Roundabout, take the 2nd exit onto City Road",
             .init(kind: .roundabout, street: "City Road", exit: 2)),
            ("At Magic Roundabout, turn left onto Main Street",
             .init(kind: .left, street: "Main Street"))
        ]
        for (text, expected) in junctions {
            assertEqual(normalize(["Start", text, "Arrive"])[1].resolvedTurn, expected, text)
        }
        for context in ["the roundabout", "The Roundabout", "the fourth roundabout", "the rotary",
                        "the traffic circle", "the mini-roundabout"] {
            let text = "At \(context), take the third exit onto Main Street"
            assertEqual(normalize(["Start", text, "Arrive"])[1].resolvedTurn,
                        NavigationTurnV1(kind: .roundabout, street: "Main Street", exit: 3),
                        "a roundabout keeps its exit in \(text)")
        }
        for text in ["Turn right onto the Left Bank Road", "Keep right to stay on the Rotary Drive",
                     "Turn right toward the Left Bank"] {
            let expected: ManeuverV1 = text.hasPrefix("Keep") ? .slightRight : .right
            assertEqual(normalize(["Start", text, "Arrive"])[1].maneuver, expected, "a lowercase name in \(text)")
        }
    }

    static func testLastStepArrivesAndLoneStepIsKept() {
        let output = normalize(["Inicia en A", "目的地は右側"])
        assertEqual(output.last?.maneuver, .arrive, "MapKit's last step is the arrival in any language")
        func fallback(_ name: String) -> [NavigationRouteStepV1] {
            MapKitStepLanguageV1.normalized([], points: straightPoints(3), fallback: (name, 147))
        }
        let lone = fallback("Ren'ai Rd Sec 4")
        assertEqual(lone.first?.geometryStartIndex, 0, "a route without instructions starts on its first point")
        assertEqual(lone.first?.geometryEndIndex, 2, "a fallback covers the full line")
        assertEqual(lone.first?.distanceMeters, 147, "a fallback has the route distance")
        assertEqual(lone.map(\.resolvedTurn), [NavigationTurnV1(kind: .straight, street: "Ren'ai Rd Sec 4")],
                    "a single step built from the route name follows that road")
        assertEqual(lone.map(\.maneuver), [.straight], "and keeps going straight")
        let unnamed = fallback("  ")
        assertEqual(unnamed.map(\.instruction), ["Continue"], "an unnamed route's lone step is no street")
        // A route name with a maneuver's word in it is still the road.
        for name in ["Straight Road", "Beachy Head Road", "Rotary Way", "Destination Drive", "Left Bank Road",
                     "Keep Right Lane", "Arrive Street", "Turn Right Lane", "Turn left", "Continue",
                     "Continue on Main", "Arrive at Home", "Gira a la izquierda por Avebury Boulevard"] {
            let named = fallback(name)
            assertEqual(named.map(\.resolvedTurn), [NavigationTurnV1(kind: .straight, street: name)],
                        "the lone step \(name) follows that road")
            assertEqual(named.map(\.maneuver), [.straight], "\(name) keeps going straight")
        }
        // Even a single real step uses the instruction reader for its language.
        for (sentence, turn) in [
            ("Continue on Main Street", NavigationTurnV1(kind: .straight, street: "Main Street")),
            ("Turn left onto Main St", NavigationTurnV1(kind: .left, street: "Main St")),
            ("Turn right onto Left Bank Road", NavigationTurnV1(kind: .right, street: "Left Bank Road")),
            ("Tournez à gauche sur Avebury Boulevard", NavigationTurnV1(kind: .left, street: "Avebury Boulevard")),
            ("Gira a la izquierda por Avebury Boulevard", NavigationTurnV1(kind: .left, street: "Avebury Boulevard"))
        ] {
            let read = MapKitStepLanguageV1.normalized(
                steps([sentence]), points: straightPoints(3), fallback: ("Other road", 147)
            )
            assertEqual(read.first?.distanceMeters, 50, "the provider supplied geometry and distance")
            assertEqual(read.map(\.resolvedTurn), [turn], "the lone step \(sentence) is read as a step")
        }
        let endpoint = NavigationRouteStepV1(
            id: 1, geometryStartIndex: 2, geometryEndIndex: 2, instruction: "Arrive at destination",
            maneuver: .arrive, distanceMeters: 0
        )
        let arrival = MapKitStepLanguageV1.normalized([endpoint], points: straightPoints(3))
        assertEqual(arrival.first?.maneuver, .arrive, "an explicit endpoint without a line still arrives")
    }

    /// Apple Maps' English names the street after "on", "onto", "at",
    /// "toward" and "to stay on"; a maneuver's word in that name ("Left",
    /// "Rotary", "Destination", "Ferry", "Third") decides nothing.
    static func testEnglishWordsInNamesDecideNothing() {
        let english = [
            "Start on Saxon Gate West",
            "Continue on Left Bank Road",
            "Keep right to stay on Rotary Drive",
            "Continue on Destination Drive",
            "Turn left onto Main St",
            "Take the exit onto Ferry Road",
            "At the roundabout, take the second exit onto Third Avenue",
            "Make a U-turn at Roundabout Way",
            "Turn right toward Left Bank",
            "Arrive at destination"
        ]
        let output = normalize(english)
        assertEqual(output.map(\.resolvedTurn), [
            NavigationTurnV1(kind: .depart, street: "Saxon Gate West"),
            NavigationTurnV1(kind: .straight, street: "Left Bank Road"),
            NavigationTurnV1(kind: .keepRight, street: "Rotary Drive", staysOnStreet: true),
            NavigationTurnV1(kind: .straight, street: "Destination Drive"),
            NavigationTurnV1(kind: .left, street: "Main St"),
            NavigationTurnV1(kind: .straight, street: "Ferry Road"),
            NavigationTurnV1(kind: .roundabout, street: "Third Avenue", exit: 2),
            NavigationTurnV1(kind: .uTurn, place: "Roundabout Way"),
            NavigationTurnV1(kind: .right, toward: "Left Bank"),
            NavigationTurnV1(kind: .arrive)
        ], "a keyword in a name is the name's")
        assertEqual(output.map(\.maneuver), [
            .straight, .straight, .slightRight, .straight, .left, .straight, .roundabout, .uTurn, .right, .arrive
        ], "the arrows follow the wording")
        // The same sentences as an earlier app saved them read the same way.
        for (index, (sentence, step)) in zip(english, output).enumerated() {
            let read = NavigationTurnReaderV1.turn(fromStored: sentence, maneuver: step.maneuver, isFirstStep: index == 0)
            assertEqual(read, step.resolvedTurn, "\(sentence), as saved, reads the same")
        }
        let last = MapKitStepLanguageV1.normalized(
            steps(["Start on Main St", "Arrive at Left Bank Road"]), points: straightPoints(4))
        assertEqual(last.last?.maneuver, .arrive, "a stop named Left is no left-side arrival")
    }
}
