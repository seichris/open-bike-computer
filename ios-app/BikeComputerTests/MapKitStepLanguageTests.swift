import Foundation

/// MapKit steps arrive in the phone's system language. The wording below was
/// captured from `MKDirections` (cycling, Milton Keynes, Amsterdam, Taipei and
/// Berlin) with `-AppleLanguages` set to each language on 2026-12-11. Each
/// list is the Milton Keynes route with Berlin's sharp left spliced in.
enum MapKitStepLanguageTests {
    static func run() {
        testEnglishStepsStayExactlyAsMapKitWroteThem()
        testAppLanguagesClassifyLikeEnglish()
        testJapaneseAndKoreanWording()
        testStreetNames()
        testTurnAngleFallbackForUnknownWording()
        testLastStepArrivesAndLoneStepIsKept()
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
                maneuver: ManeuverV1.infer(from: instruction),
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

    static func testEnglishStepsStayExactlyAsMapKitWroteThem() {
        let input = steps(english)
        let output = MapKitStepLanguageV1.normalized(input, points: straightPoints(english.count + 2))
        assertEqual(output, input, "English MapKit steps keep their text and inferred maneuver")
        assert(MapKitStepLanguageV1.isEnglish("Turn right onto Grimburgwal"), "English is recognised")
        assert(!MapKitStepLanguageV1.isEnglish("Continuez sur Falmouth Place"),
               "French Continuez is not the English word continue")
        assert(!MapKitStepLanguageV1.isEnglish("Vous arriverez à destination"),
               "a word French shares with English does not make a step English")
    }

    static func testAppLanguagesClassifyLikeEnglish() {
        let englishInstructions = [
            "Start on Saxon Gate West",
            "Make a U-turn",
            "Turn left onto Avebury Boulevard",
            "Turn left",
            "Continue onto Falmouth Place",
            "Turn right",
            "Enter the roundabout",
            "Take a slight right turn onto Pear Tree Lane",
            "Take a sharp left turn onto Ebertstraße",
            "Arrive at the destination"
        ]
        for (language, instructions) in translations.sorted(by: { $0.key < $1.key }) {
            let output = normalize(instructions)
            assertEqual(output.map(\.maneuver), expected, "\(language) maneuvers match English")
            assertEqual(output.map(\.instruction), englishInstructions,
                        "\(language) steps become English instructions with their street names")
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

    static func testLastStepArrivesAndLoneStepIsKept() {
        let output = normalize(["Inicia en A", "目的地は右側"])
        assertEqual(output.last?.maneuver, .arrive, "MapKit's last step is the arrival in any language")
        let lone = steps(["Ren'ai Rd Sec 4"])
        assertEqual(MapKitStepLanguageV1.normalized(lone, points: straightPoints(3)), lone,
                    "a single step built from the route name is left alone")
    }
}
