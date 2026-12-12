import Foundation

/// The instruction templates in every app language, the writer that fills
/// them from step data, and the English reader for steps without data.
enum NavigationInstructionWriterTests {
    static func run() {
        testEveryKindInEveryLanguage()
        testSamplesPerLanguage()
        testChineseStreetSpacing()
        testWalkNotices()
        testEnglishReader()
        testStoredStepsKeepTheirHash()
        testLanguages()
        print("Navigation instruction writer tests passed")
    }

    private static let kinds = NavigationTurnKindV1.allCases

    /// Every kind, with and without a street, writes a nonempty sentence
    /// with no placeholder left, and the street appears exactly as given.
    static func testEveryKindInEveryLanguage() {
        for language in NavigationInstructionLanguageV1.allCases {
            for template in NavigationInstructionTemplateV1.allCases {
                let text = NavigationInstructionTemplatesV1.text(template, in: language)
                assert(!text.isEmpty, "\(template) has \(language.rawValue) text")
                for placeholder in template.placeholders {
                    assert(text.contains("{\(placeholder)}"), "\(template) \(language.rawValue) has {\(placeholder)}")
                }
            }
            for exit in 1...10 {
                assert(NavigationInstructionTemplatesV1.exitOrdinal(exit, in: language)?.isEmpty == false,
                       "exit \(exit) in \(language.rawValue)")
            }
            assertEqual(NavigationInstructionTemplatesV1.exitOrdinal(11, in: language), nil, "no eleventh exit")
            for kind in kinds {
                let plain = NavigationInstructionWriterV1.sentence(
                    for: NavigationTurnV1(kind: kind, place: "Bakery"), in: language
                )
                let named = NavigationInstructionWriterV1.sentence(
                    for: NavigationTurnV1(kind: kind, street: "Saxon Street", exit: 2, place: "Bakery"), in: language
                )
                for sentence in [plain, named] {
                    assert(!sentence.isEmpty && !sentence.contains("{") && !sentence.contains("}"),
                           "\(kind) \(language.rawValue) is filled: \(sentence)")
                }
                let takesStreet = ![.arrive, .arriveLeft, .arriveRight, .arriveAt, .continueTo,
                                    .followGPXRoute, .followStravaRoute, .rejoinRoute].contains(kind)
                assertEqual(named.contains("Saxon Street"), takesStreet,
                            "\(kind) \(language.rawValue) names the street when it has one: \(named)")
                assertEqual(plain.contains("Saxon Street"), false, "\(kind) \(language.rawValue) without a street")
            }
        }
    }

    /// Five maneuvers per language, as the iPhone and Watch show them.
    static func testSamplesPerLanguage() {
        let turns = [
            NavigationTurnV1(kind: .left, street: "Main Street"),
            NavigationTurnV1(kind: .bearRight),
            NavigationTurnV1(kind: .roundabout, street: "Saxon Street", exit: 2),
            NavigationTurnV1(kind: .uTurn),
            NavigationTurnV1(kind: .arriveAt, place: "Bakery")
        ]
        let expected: [NavigationInstructionLanguageV1: [String]] = [
            .english: ["Turn left onto Main Street", "Bear right",
                       "At the roundabout, take the second exit onto Saxon Street", "Make a U-turn",
                       "Arrive at Bakery"],
            .german: ["Links abbiegen auf Main Street", "Halb rechts abbiegen",
                      "Im Kreisverkehr die zweite Ausfahrt auf Saxon Street nehmen", "Wenden", "Ankunft: Bakery"],
            .spanish: ["Gira a la izquierda por Main Street", "Gira ligeramente a la derecha",
                       "En la rotonda, toma la segunda salida por Saxon Street", "Cambia de sentido",
                       "Llegada a Bakery"],
            .french: ["Tournez à gauche sur Main Street", "Tournez légèrement à droite",
                      "Au rond-point, prenez la deuxième sortie sur Saxon Street", "Faites demi-tour",
                      "Arrivée à Bakery"],
            .italian: ["Gira a sinistra su Main Street", "Gira leggermente a destra",
                       "Alla rotonda, prendi la seconda uscita su Saxon Street", "Fai inversione a U",
                       "Arrivo a Bakery"],
            .chineseSimplified: ["左转进入 Main Street", "稍向右转", "在环岛处，从第2个出口驶出，进入 Saxon Street",
                                 "掉头", "到达 Bakery"],
            .chineseTraditional: ["左轉進入 Main Street", "稍向右轉", "在圓環，從第2個出口駛出，進入 Saxon Street",
                                  "迴轉", "抵達 Bakery"]
        ]
        for language in NavigationInstructionLanguageV1.allCases {
            assertEqual(turns.map { NavigationInstructionWriterV1.sentence(for: $0, in: language) },
                        expected[language] ?? [], "\(language.rawValue) samples")
        }
    }

    /// Chinese street names stay as given; a Latin one is set off by spaces.
    static func testChineseStreetSpacing() {
        func chinese(_ street: String) -> String {
            NavigationInstructionWriterV1.sentence(for: NavigationTurnV1(kind: .right, street: street),
                                                   in: .chineseSimplified)
        }
        assertEqual(chinese("Zhongshan Lu"), "右转进入 Zhongshan Lu", "a Latin street gets a space")
        assertEqual(chinese("中山路"), "右转进入中山路", "a Chinese street does not")
        assertEqual(chinese("Avenida 24 de Julho"), "右转进入 Avenida 24 de Julho", "names are kept as given")
    }

    static func testWalkNotices() {
        let walk = NavigationTurnV1(kind: .left, street: "Rua do Ginjal", walkBeforeMeters: 87, walkAfterMeters: 1_842)
        assertEqual(NavigationInstructionWriterV1.sentence(for: walk, in: .english, usesMetricSystem: true),
                    "Walk your bike 90 m. Turn left onto Rua do Ginjal. Walk your bike 1.8 km", "English walks")
        assertEqual(NavigationInstructionWriterV1.sentence(for: walk, in: .german, usesMetricSystem: true),
                    "Fahrrad 90 m schieben. Links abbiegen auf Rua do Ginjal. Fahrrad 1,8 km schieben",
                    "German walks with a decimal comma")
        assertEqual(NavigationInstructionWriterV1.sentence(for: walk, in: .chineseTraditional, usesMetricSystem: false),
                    "牽車步行 300 ft。左轉進入 Rua do Ginjal。牽車步行 1.1 mi", "Chinese sentences, imperial units")
        assertEqual(NavigationInstructionWriterV1.offRoute(in: .english), "Off route — return to saved route",
                    "the off-route line the Bicino showed before")
    }

    /// Steps saved before steps carried data are read from their English.
    static func testEnglishReader() {
        func read(_ text: String, _ maneuver: ManeuverV1) -> NavigationTurnV1 {
            NavigationTurnReaderV1.turn(fromEnglish: text, maneuver: maneuver)
        }
        assertEqual(read("Turn left onto Avebury Boulevard", .left),
                    NavigationTurnV1(kind: .left, street: "Avebury Boulevard"), "onto")
        assertEqual(read("Keep left to stay on شارع الدرار.", .slightLeft),
                    NavigationTurnV1(kind: .keepLeft, street: "شارع الدرار"), "Valhalla keep left")
        assertEqual(read("Bear right toward Al Safa Street.", .slightRight), NavigationTurnV1(kind: .bearRight),
                    "a heading is not a street")
        assertEqual(read("Turn left onto the walkway. Walk your bike 140 m.", .left),
                    NavigationTurnV1(kind: .left, walkAfterMeters: 140), "an old walk notice and a generic way")
        assertEqual(read("Walk your bike 160 m. Turn left to stay on Piazza dei Pitti.", .left),
                    NavigationTurnV1(kind: .left, street: "Piazza dei Pitti", walkBeforeMeters: 160),
                    "a route that started on foot")
        assertEqual(read("Enter the roundabout and take the 2nd exit onto Drove Road.", .roundabout),
                    NavigationTurnV1(kind: .roundabout, street: "Drove Road", exit: 2), "Valhalla roundabout")
        assertEqual(read("At the roundabout, turn left onto The Magic Roundabout", .roundabout),
                    NavigationTurnV1(kind: .roundaboutLeft, street: "The Magic Roundabout"),
                    "a street named Roundabout does not decide the turn")
        assertEqual(read("Arrive at Bakery", .straight), NavigationTurnV1(kind: .arriveAt, place: "Bakery"),
                    "a Create a Route stop")
        assertEqual(read("Arrive at destination", .arrive), NavigationTurnV1(kind: .arrive), "the MapKit fallback")
        assertEqual(read("Your destination is on the right.", .arrive), NavigationTurnV1(kind: .arriveRight),
                    "the side")
        assertEqual(read("Continue to Summit", .straight), NavigationTurnV1(kind: .continueTo, place: "Summit"),
                    "a GPX cue")
        assertEqual(read("Follow Strava route", .straight), NavigationTurnV1(kind: .followStravaRoute), "Strava")
        assertEqual(read("Rejoin saved route", .right), NavigationTurnV1(kind: .rejoinRoute), "a detour's rejoin")
        assertEqual(read("Make a U-turn at Midsummer Boulevard", .uTurn), NavigationTurnV1(kind: .uTurn),
                    "a place to turn at is not a street onto")
        assertEqual(read("Start on Saxon Gate West", .straight),
                    NavigationTurnV1(kind: .depart, street: "Saxon Gate West"), "the first step")
    }

    /// A route saved before steps had data decodes and re-encodes to the
    /// same bytes (archives are hashed); a new step stores its data.
    static func testStoredStepsKeepTheirHash() {
        let old = NavigationRouteStepV1(id: 1, geometryStartIndex: 0, geometryEndIndex: 1,
                                        instruction: "Turn left onto Main Street.", maneuver: .left, distanceMeters: 50)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let oldJSON = String(decoding: try! encoder.encode(old), as: UTF8.self)
        assert(!oldJSON.contains("turn\""), "an old step encodes no turn: \(oldJSON)")
        let decoded = try! JSONDecoder().decode(NavigationRouteStepV1.self, from: Data(oldJSON.utf8))
        assertEqual(String(decoding: try! encoder.encode(decoded), as: UTF8.self), oldJSON, "and round-trips exactly")
        assertEqual(decoded.resolvedTurn, NavigationTurnV1(kind: .left, street: "Main Street"), "its data is read")

        let new = NavigationRouteStepV1(id: 2, geometryStartIndex: 0, geometryEndIndex: 1,
                                        turn: NavigationTurnV1(kind: .roundabout, street: "Drove Road", exit: 3),
                                        distanceMeters: 50)
        assertEqual(new.instruction, "At the roundabout, take the third exit onto Drove Road", "English is stored")
        assertEqual(new.maneuver, .roundabout, "the kind's arrow")
        let again = try! JSONDecoder().decode(NavigationRouteStepV1.self, from: try! encoder.encode(new))
        assertEqual(again, new, "the data survives storage")
        assert(!NavigationTurnV1(kind: .left, walkAfterMeters: -1).isValid, "negative walks are invalid")
        assertEqual(NavigationTurnV1(kind: .roundabout, exit: 12).exit, nil, "exits beyond ten are dropped")
        assertEqual(NavigationTurnV1(kind: .left, street: "  ").street, nil, "a blank street is none")
    }

    static func testLanguages() {
        typealias Language = NavigationInstructionLanguageV1
        assertEqual(Language.app(preferredLocalizations: ["de"]), .german, "German app")
        assertEqual(Language.app(preferredLocalizations: ["zh-Hant"]), .chineseTraditional, "Traditional Chinese")
        assertEqual(Language.app(preferredLocalizations: ["zh-HK"]), .chineseTraditional, "Hong Kong")
        assertEqual(Language.app(preferredLocalizations: ["zh-Hans"]), .chineseSimplified, "Simplified Chinese")
        assertEqual(Language.app(preferredLocalizations: ["ja", "fr"]), .french, "first supported language")
        assertEqual(Language.app(preferredLocalizations: ["Base"]), .english, "English otherwise")
        assertEqual(Language.device, .english, "the Bicino reads English until it reports a language")
        assertEqual(Language.english.speechVoiceLanguage(systemVoiceLanguage: "en-GB"), "en-GB", "British voice")
        assertEqual(Language.english.speechVoiceLanguage(systemVoiceLanguage: "de-DE"), "en-US", "an English voice")
        assertEqual(Language.french.speechVoiceLanguage(systemVoiceLanguage: "fr-CA"), "fr-CA", "Canadian French")
        assertEqual(Language.german.speechVoiceLanguage(systemVoiceLanguage: "en-US"), "de-DE", "a German voice")
        assertEqual(Language.chineseTraditional.speechVoiceLanguage(systemVoiceLanguage: "zh-HK"), "zh-HK", "Cantonese")
        assertEqual(Language.chineseTraditional.speechVoiceLanguage(systemVoiceLanguage: "zh-CN"), "zh-TW",
                    "Traditional Chinese is not read with a mainland voice")
        assertEqual(Language.chineseSimplified.speechVoiceLanguage(systemVoiceLanguage: "en-US"), "zh-CN", "Mandarin")
    }
}
