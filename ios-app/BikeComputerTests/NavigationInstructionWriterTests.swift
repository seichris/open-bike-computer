import Foundation

/// The instruction templates in every app language, the writer that fills
/// them from step data, and the English reader for steps without data.
enum NavigationInstructionWriterTests {
    static func run() {
        testEveryKindInEveryLanguage()
        testSamplesPerLanguage()
        testChineseStreetSpacing()
        testWalkNotices()
        testShortWalkNotices()
        testShortWalks()
        testEnglishNamesWithManeuverWords()
        testEnglishReader()
        testStayingOnTheSameRoad()
        testStoredStepsKeepTheirHash()
        testStoredSentencesReadBackExactly()
        testNamesWithTemplateWordsReadBackExactly()
        testEarlierAppleMapsStepsInEveryLanguage()
        testStoredWalksDoNotDependOnThePhone()
        testProviderEnglishKeepsItsMeaning()
        testAppPlaceholderStops()
        testPhoneShowsWholeInstruction()
        testDevicePacketsKeepTheManeuver()
        testWatchPacketsFitTheWriteLength()
        testArchivesStayReadableByEveryVersion()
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
                // A ferry given a place says where it goes instead.
                let takesStreet = ![.arrive, .arriveLeft, .arriveRight, .arriveAt, .arriveAtDroppedPin,
                                    .arriveAtCurrentLocation, .continueTo, .ferry,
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

    static func testShortWalkNotices() {
        for street: String? in [nil, "Main", "A toward B"] {
            for distance in [1.0, 4, 5, 9] {
                let turn = NavigationTurnV1(kind: .left, street: street,
                                            walkBeforeMeters: distance, walkAfterMeters: distance)
                assertReadsBack(turn, "a short walk stays separate from the street")
            }
        }
        let tiny = NavigationTurnV1(kind: .left, street: "Main", walkAfterMeters: 0.4)
        let sentence = NavigationInstructionWriterV1.storedSentence(for: tiny)
        let read = NavigationTurnReaderV1.turn(fromStored: sentence, maneuver: .left)
        assertEqual(read.street, "Main", "a sub-metre notice cannot become part of the street")
        assert((read.walkAfterMeters ?? 0) > 0, "a positive walk stays positive")
        for language in NavigationInstructionLanguageV1.allCases {
            let walk = NavigationInstructionWriterV1.walkLength(4, in: language, usesMetricSystem: false)
            assertEqual(walk, "13 ft", "short walks are still useful in feet")
        }
    }

    static func testShortWalks() {
        func read(_ text: String, _ maneuver: ManeuverV1 = .left) -> NavigationTurnV1 {
            NavigationTurnReaderV1.turn(fromStored: text, maneuver: maneuver)
        }
        for (meters, metricText, feetText) in [(0.0, "1 m", "1 ft"), (1.0, "1 m", "3 ft"), (4.0, "4 m", "13 ft")] {
            for street in [nil, "Main"] as [String?] {
                for (before, after) in [(meters, nil), (nil, meters), (meters, meters)] as [(Double?, Double?)] {
                    let turn = NavigationTurnV1(kind: .left, street: street,
                                                walkBeforeMeters: before, walkAfterMeters: after)
                    let context = "\(meters) m walk \(before == nil ? "after" : "before"), street \(street ?? "none")"
                    for (metric, length) in [(true, metricText), (false, feetText)] {
                        let sentence = NavigationInstructionWriterV1.sentence(
                            for: turn, in: .english, usesMetricSystem: metric)
                        assert(sentence.contains("Walk your bike \(length)") && !sentence.contains(" 0 "),
                               "\(context): \(sentence) names the rounded walk")
                        let shown = read(sentence)
                        assertEqual(shown.street, street, "\(context): \(sentence) keeps the street apart")
                        assertEqual(shown.walkBeforeMeters != nil, before != nil, "\(context): \(sentence) walk before")
                        assertEqual(shown.walkAfterMeters != nil, after != nil, "\(context): \(sentence) walk after")
                    }
                    let stored = NavigationInstructionWriterV1.storedSentence(for: turn)
                    let back = read(stored)
                    var canonical = turn
                    canonical.walkBeforeMeters = before.map { max(1, $0) }
                    canonical.walkAfterMeters = after.map { max(1, $0) }
                    assertEqual(back, canonical, "\(context): \(stored) retains the walk")
                    assertEqual(NavigationInstructionWriterV1.storedSentence(for: back), stored,
                                "\(context): \(stored) is written again unchanged")
                }
            }
        }
        // "0 m", as an earlier version wrote a few metres, is a walk, not
        // part of the street.
        assertEqual(read("Continue on Main. Walk your bike 0 m", .straight),
                    NavigationTurnV1(kind: .straight, street: "Main", walkAfterMeters: 1), "an earlier 0 m walk after")
        assertEqual(read("Walk your bike 0 m. Turn left onto Main Street."),
                    NavigationTurnV1(kind: .left, street: "Main Street", walkBeforeMeters: 1), "an earlier 0 m walk before")
        assertEqual(read("Turn left onto Main Street. Walk your bike 0 ft."),
                    NavigationTurnV1(kind: .left, street: "Main Street", walkAfterMeters: 1 / 3.280_839_895), "0 ft")
        assert(read("Walk your bike 0 m. Turn left").isValid, "a read walk is a valid walk")
        // A notice with a length no reader knows is kept as saved, not
        // taken into the street.
        for text in [
            "Continue on Main. Walk your bike far", "Turn left toward Lisbon. Walk your bike a bit.",
            "Turn left onto Main. Walk your bike nan m", "Turn left onto Main. Walk your bike inf km",
            "Turn left onto Main. Walk your bike 1e308 mi", "Turn left onto Main. Walk your bike 1001 km",
            "Walk your bike -4 m. Turn left onto Main", "Walk your bike 1e308 mi. Turn left onto Main"
        ] {
            let kept = read(text)
            assertEqual(kept.verbatim, text, "\(text) is kept as saved")
            assert(kept.street?.contains("Walk") != true && kept.toward?.contains("Walk") != true,
                   "\(text) puts no notice in a name")
        }
        for name in ["Walk your bike Ave", "Main. Walk your bike far", "Main. Walk your bike 0 m",
                     "Main. Walk your bike 4 m"] {
            let turn = NavigationTurnV1(kind: .left, street: name)
            assertEqual(read(NavigationInstructionWriterV1.storedSentence(for: turn)), turn,
                        "a literal name containing a notice survives storage")
        }
    }

    static func testEnglishNamesWithManeuverWords() {
        func read(_ text: String, _ maneuver: ManeuverV1) -> NavigationTurnV1 {
            NavigationTurnReaderV1.turn(fromStored: text, maneuver: maneuver)
        }
        assertEqual(read("Continue on Left Bank Road.", .straight),
                    NavigationTurnV1(kind: .straight, street: "Left Bank Road"), "Left in a name")
        assertEqual(read("Keep right to stay on Rotary Drive.", .slightRight),
                    NavigationTurnV1(kind: .keepRight, street: "Rotary Drive", staysOnStreet: true), "Rotary in a name")
        assertEqual(read("Continue on Destination Drive.", .straight),
                    NavigationTurnV1(kind: .straight, street: "Destination Drive"), "Destination in a name")
        assertEqual(read("Take the exit onto Ferry Road.", .straight),
                    NavigationTurnV1(kind: .straight, street: "Ferry Road"), "Ferry in a name")
        assertEqual(read("Make a U-turn at Roundabout Way.", .uTurn),
                    NavigationTurnV1(kind: .uTurn, place: "Roundabout Way"), "a U-turn at a name")
        assertEqual(read("Turn left onto Main St.", .left), NavigationTurnV1(kind: .left, street: "Main St"),
                    "a real left")
        assertEqual(read("Arrive at destination.", .arrive), NavigationTurnV1(kind: .arrive), "a real arrival")
        assertEqual(read("Your destination is on the left.", .arrive), NavigationTurnV1(kind: .arriveLeft),
                    "the side of an arrival")
        assertEqual(NavigationTurnReaderV1.wording(inEnglish: "Keep right to stay on Rotary Drive"), "Keep right",
                    "the name is cut at to stay on")
        assertEqual(NavigationTurnReaderV1.wording(inEnglish: "Turn right toward Left Bank"), "Turn right",
                    "and at toward")
        assertEqual(NavigationTurnReaderV1.wording(inEnglish: "Your destination is on the right"),
                    "Your destination is on the right", "but not before a lowercase word")
    }

    static func testStayingOnTheSameRoad() {
        let stay = NavigationTurnV1(kind: .keepLeft, street: "Main Street", staysOnStreet: true)
        let join = NavigationTurnV1(kind: .keepLeft, street: "Main Street")
        assertEqual(NavigationInstructionWriterV1.storedSentence(for: stay),
                    "Keep left to stay on Main Street", "a fork on the same road")
        assertEqual(NavigationInstructionWriterV1.storedSentence(for: join),
                    "Keep left onto Main Street", "a fork onto a different road")
        for language in NavigationInstructionLanguageV1.allCases {
            let sentence = NavigationInstructionWriterV1.sentence(for: stay, in: language)
            assert(sentence.contains("Main Street") &&
                   sentence != NavigationInstructionWriterV1.sentence(for: join, in: language),
                   "the road distinction survives in \(language): \(sentence)")
        }
        let apple = MapKitStepLanguageV1.turn(from: "Keep right to stay on Hauptstraße toward Berlin.",
                                              isFirstStep: false, isLastStep: false, turnDegrees: nil)
        assertEqual(apple, NavigationTurnV1(kind: .keepRight, street: "Hauptstraße",
                                            staysOnStreet: true, toward: "Berlin"), "Apple Maps sign and road")
        let embedded = NavigationTurnReaderV1.providerTurn(fromEnglish: "Keep left onto Way to Stay On Main.",
                                                         maneuver: .slightLeft)
        assertEqual(embedded, NavigationTurnV1(kind: .keepLeft, street: "Way to Stay On Main"),
                    "words inside a street name do not change the maneuver")
        for kind in kinds where kind.canStayOnStreet {
            for street: String? in [nil, "this road", "St. John’s Rd.", "A toward B", "Łódzka Straße"] {
                let turn = NavigationTurnV1(kind: kind, street: street, staysOnStreet: true,
                                            toward: "Gate 2", usesCrosswalk: true, walkAfterMeters: 140)
                assertReadsBack(turn, "keeping the same road, including quoted names and walk notices")
            }
        }
    }

    /// Steps saved before steps carried data are read from their English.
    static func testEnglishReader() {
        func read(_ text: String, _ maneuver: ManeuverV1) -> NavigationTurnV1 {
            NavigationTurnReaderV1.turn(fromStored: text, maneuver: maneuver)
        }
        assertEqual(read("Turn left onto Avebury Boulevard", .left),
                    NavigationTurnV1(kind: .left, street: "Avebury Boulevard"), "onto")
        assertEqual(read("Keep left to stay on شارع الدرار.", .slightLeft),
                    NavigationTurnV1(kind: .keepLeft, street: "شارع الدرار", staysOnStreet: true), "Valhalla keep left")
        assertEqual(read("Bear right toward Al Safa Street.", .slightRight),
                    NavigationTurnV1(kind: .bearRight, toward: "Al Safa Street"), "a sign's destination is not a street")
        assertEqual(read("Turn left onto the walkway. Walk your bike 140 m.", .left),
                    NavigationTurnV1(kind: .left, walkAfterMeters: 140), "an old walk notice and a generic way")
        assertEqual(read("Walk your bike 160 m. Turn left to stay on Piazza dei Pitti.", .left),
                    NavigationTurnV1(kind: .left, street: "Piazza dei Pitti", staysOnStreet: true, walkBeforeMeters: 160),
                    "a route that started on foot")
        assertEqual(read("Enter the roundabout and take the 2nd exit onto Drove Road.", .roundabout),
                    NavigationTurnV1(kind: .roundabout, street: "Drove Road", exit: 2), "Valhalla roundabout")
        assertEqual(read("At the 2nd roundabout, take the first exit onto City Road", .roundabout),
                    NavigationTurnV1(kind: .roundabout, street: "City Road", exit: 1),
                    "the junction ordinal is distinct from the exit ordinal")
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
        assertEqual(read("Make a U-turn at Midsummer Boulevard.", .uTurn),
                    NavigationTurnV1(kind: .uTurn, place: "Midsummer Boulevard"), "the crossing a U-turn is made at")
        assertEqual(read("Make a left U-turn onto Main Street.", .uTurn),
                    NavigationTurnV1(kind: .uTurn, street: "Main Street"), "the street a U-turn leads onto")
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
        let encoded = try! encoder.encode(new)
        let again = try! JSONDecoder().decode(NavigationRouteStepV1.self, from: encoded)
        assertEqual(again, new, "the data survives storage")
        let newFields = try! JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        let oldFields = try! JSONSerialization.jsonObject(with: Data(oldJSON.utf8)) as! [String: Any]
        assertEqual(Set(newFields.keys), Set(oldFields.keys), "a new turn keeps the old step's archive fields")
        assert(!NavigationTurnV1(kind: .left, walkAfterMeters: -1).isValid, "negative walks are invalid")
        assertEqual(NavigationTurnV1(kind: .roundabout, exit: 12).exit, nil, "exits beyond ten are dropped")
        assertEqual(NavigationTurnV1(kind: .left, street: "  ").street, nil, "a blank street is none")
    }

    /// The turn its sentence states: the fields its kind writes. A field
    /// the kind does not write (a heading on a left turn) is not stored.
    static func written(_ turn: NavigationTurnV1) -> NavigationTurnV1 {
        var turn = turn
        let streetKinds: Set<NavigationTurnKindV1> = [
            .depart, .walk, .straight, .bearLeft, .bearRight, .left, .right, .sharpLeft, .sharpRight, .uTurn,
            .keepLeft, .keepRight, .merge, .roundabout, .roundaboutStraight, .roundaboutLeft, .roundaboutRight,
            .exitRoundabout, .ferry, .continueTo
        ]
        if turn.kind == .continueTo, turn.place == nil { turn.kind = .straight }
        if turn.kind == .arriveAt, turn.place == nil { turn.kind = .arrive }
        if !streetKinds.contains(turn.kind) || (turn.kind == .ferry && turn.place != nil) ||
            (turn.kind == .continueTo) {
            turn.street = nil
        }
        if turn.kind != .roundabout { turn.exit = nil }
        if turn.kind != .depart, turn.kind != .walk { turn.heading = nil }
        let placeKinds: Set<NavigationTurnKindV1> = [.arriveAt, .continueTo, .ferry, .uTurn]
        if !placeKinds.contains(turn.kind) || (turn.kind == .uTurn && turn.street != nil) { turn.place = nil }
        return turn
    }

    private static func assertReadsBack(_ turn: NavigationTurnV1, _ context: String) {
        let stored = NavigationInstructionWriterV1.storedSentence(for: turn)
        let read = NavigationTurnReaderV1.turn(fromStored: stored, maneuver: turn.kind.maneuver)
        assertEqual(read, written(turn), "\(context): \(stored) reads back exactly")
        assert(stored.utf8.count <= NavigationInstructionWriterV1.maximumStoredBytes, "\(stored) fits the contract")
    }

    /// Every sentence the templates write for a route reads back as the
    /// same data, so storing only the English sentence loses nothing.
    static func testStoredSentencesReadBackExactly() {
        let streets: [String?] = [nil, "St. Mary's Road", "Stratford on Avon Road", "中山路", "شارع السطوة/D90"]
        var checked = 0
        for kind in kinds {
            for street in streets {
                for exit in [nil, 10] {
                    for heading in [nil, NavigationCompassHeadingV1.southwest] {
                        for toward in [nil, "Lisboa"] {
                            for crosswalk in [false, true] {
                                for walks in [(nil, nil), (90.0, nil), (nil, 1_800.0)] as [(Double?, Double?)] {
                                    let turn = NavigationTurnV1(
                                        kind: kind, street: street, exit: exit,
                                        place: [.arriveAt, .continueTo, .ferry, .uTurn].contains(kind) ? "Café Nero" : nil,
                                        heading: heading, toward: toward, usesCrosswalk: crosswalk,
                                        walkBeforeMeters: walks.0, walkAfterMeters: walks.1
                                    )
                                    assertReadsBack(turn, "\(kind)")
                                    let stored = NavigationInstructionWriterV1.storedSentence(for: turn)
                                    assert(!stored.contains("\""), "ordinary names are stored plainly: \(stored)")
                                    let read = NavigationTurnReaderV1.turn(fromStored: stored, maneuver: kind.maneuver)
                                    for language in NavigationInstructionLanguageV1.allCases {
                                        assertEqual(NavigationInstructionWriterV1.sentence(for: read, in: language),
                                                    NavigationInstructionWriterV1.sentence(for: turn, in: language),
                                                    "\(stored) reads the same in \(language.rawValue)")
                                    }
                                    checked += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        assert(checked > 5_000, "the whole product of fields")
        // The fields each kind writes come back exactly.
        let exact = [
            NavigationTurnV1(kind: .roundabout, street: "Drove Road", exit: 7, walkAfterMeters: 140),
            NavigationTurnV1(kind: .depart, street: "Main Street", heading: .north, toward: "Elm Street"),
            NavigationTurnV1(kind: .walk, heading: .south),
            NavigationTurnV1(kind: .ferry, place: "Central Pier"),
            NavigationTurnV1(kind: .ferry, street: "Cacilhas – Cais do Sodré Ferry"),
            NavigationTurnV1(kind: .sharpLeft, street: "Ebertstraße", usesCrosswalk: true),
            NavigationTurnV1(kind: .uTurn, street: "Midsummer Boulevard"),
            NavigationTurnV1(kind: .uTurn, place: "Midsummer Boulevard"),
            NavigationTurnV1(kind: .merge, street: "High Street"),
            NavigationTurnV1(kind: .left, street: "St. Mary's Road", walkBeforeMeters: 160),
            NavigationTurnV1(kind: .arriveAt, place: "Dropped Pins Café"),
            NavigationTurnV1(kind: .arriveAtDroppedPin),
            NavigationTurnV1(kind: .arriveAtCurrentLocation)
        ]
        for turn in exact {
            let step = NavigationRouteStepV1(id: 1, geometryStartIndex: 0, geometryEndIndex: 1, turn: turn,
                                             distanceMeters: 10)
            let saved = try! JSONDecoder().decode(NavigationRouteStepV1.self, from: try! JSONEncoder().encode(step))
            assertEqual(saved.resolvedTurn, turn, "a saved \(step.instruction) keeps its data")
        }
    }

    /// Names that hold the templates' own words or punctuation, in every
    /// field: what is stored reads back as exactly the same data.
    static func testNamesWithTemplateWordsReadBackExactly() {
        let names = [
            "Hauptstr.", "Rua Dr. Silva Jr.", "Café, Inc.", "St. Mary's Road", "A toward B", "toward B", "A toward",
            "Main onto Side", "Stratford on Avon Road", "North on Main", "on", "onto", "Destination",
            "the destination", "your destination", "Dropped Pin", "Current Location", "Walk your bike",
            "Walk your bike 5 m. Elm", "Elm. Walk your bike 200 m", "Elm. Walk your bike 1.8 km",
            "Use the crosswalk. Elm", "Use the crosswalk", "Turn left onto Elm", "Rejoin saved route",
            "Follow Strava route", "Take the ferry (X)", "X)", "(X", "north", "second", "a, b", ",", ".", "..",
            "end.", "\"Quoted\"", "The \"Mall\"", "\"", "\"\"", "Say \"hi\" toward \"there\"",
            "Line\nBreak", "中山路", "中山路。", "شارع السطوة/D90", "A/B", "Avenida 24 de Julho",
            "Saint-Ouen. Walk your bike 1.8 km", "Arrive at X", ". Walk your bike 5 m", "X\" toward \"Y"
        ]
        var checked = 0
        for kind in kinds {
            for name in names {
                let variants = [
                    NavigationTurnV1(kind: kind, street: name, exit: 2, heading: .east),
                    NavigationTurnV1(kind: kind, place: name),
                    NavigationTurnV1(kind: kind, street: "Elm Street", toward: name),
                    NavigationTurnV1(kind: kind, street: name, toward: name, usesCrosswalk: true),
                    NavigationTurnV1(kind: kind, place: name, toward: "Lisboa", walkBeforeMeters: 50),
                    NavigationTurnV1(kind: kind, street: name, walkAfterMeters: 200),
                    NavigationTurnV1(kind: kind, street: name, place: name, toward: name,
                                     walkBeforeMeters: 1_800, walkAfterMeters: 60)
                ]
                for turn in variants {
                    assertReadsBack(turn, "\(kind) with \(name.debugDescription)")
                    checked += 1
                }
            }
        }
        for first in names {
            for second in names {
                for turn in [
                    NavigationTurnV1(kind: .left, street: first, toward: second),
                    NavigationTurnV1(kind: .roundabout, street: first, exit: 3, toward: second),
                    NavigationTurnV1(kind: .depart, street: first, heading: .north, toward: second),
                    NavigationTurnV1(kind: .ferry, place: first, toward: second),
                    NavigationTurnV1(kind: .uTurn, place: first, toward: second)
                ] {
                    assertReadsBack(turn, "\(first.debugDescription) toward \(second.debugDescription)")
                    checked += 1
                }
            }
        }
        assert(checked > 20_000, "every kind with every name")

        // The cases a review found, as the rider sees them.
        func stored(_ turn: NavigationTurnV1) -> String { NavigationInstructionWriterV1.storedSentence(for: turn) }
        func read(_ turn: NavigationTurnV1) -> NavigationTurnV1 {
            NavigationTurnReaderV1.turn(fromStored: stored(turn), maneuver: turn.kind.maneuver)
        }
        let abbreviated = NavigationTurnV1(kind: .left, street: "Hauptstr.")
        assertEqual(stored(abbreviated), "Turn left onto \"Hauptstr.\"", "a name ending in a period is quoted")
        assertEqual(NavigationInstructionWriterV1.sentence(for: read(abbreviated), in: .german),
                    "Links abbiegen auf Hauptstr.", "and keeps its period")
        let walk = NavigationTurnV1(kind: .walk, street: "Rua Dr. Silva Jr.")
        assertEqual(read(walk), walk, "a walk on such a street stays a walk")
        let crossing = NavigationTurnV1(kind: .left, street: "Hauptstr.", usesCrosswalk: true)
        assertEqual(stored(crossing), "Use the crosswalk. Turn left onto \"Hauptstr.\"", "the crossing is kept")
        assertEqual(read(crossing), crossing, "and read")
        for stop in ["Destination", "the destination", "your destination", "Dropped Pin", "Current Location"] {
            let named = NavigationTurnV1(kind: .arriveAt, place: stop)
            assertEqual(stored(named), "Arrive at \"\(stop)\"", "a stop named \(stop) is quoted")
            assertEqual(read(named), named, "and stays the rider's \(stop)")
            assertEqual(NavigationInstructionWriterV1.sentence(for: read(named), in: .german), "Ankunft: \(stop)",
                        "in German too")
        }
        let toward = NavigationTurnV1(kind: .right, street: "Strada toward Mare")
        assertEqual(read(toward), toward, "a name with toward in it is one street")
        assertEqual(NavigationInstructionWriterV1.sentence(for: read(toward), in: .german),
                    "Rechts abbiegen auf Strada toward Mare", "not a street and a sign")
        // Ordinary names, as before, store the plain sentence.
        assertEqual(stored(NavigationTurnV1(kind: .left, street: "St. Mary's Road", toward: "Hauptstr.")),
                    "Turn left onto \"St. Mary's Road\" toward \"Hauptstr.\"", "a quoted sentence quotes every name")
        assertEqual(stored(NavigationTurnV1(kind: .left, street: "Hauptstr.", toward: "Lisboa")),
                    "Turn left onto Hauptstr. toward Lisboa", "a period inside the sentence needs no quotes")
    }

    /// Apple Maps steps an earlier app version saved in the phone's
    /// language: read into data where the wording is known, shown, spoken
    /// and sent as saved where it is not, never as a plain "Continue".
    static func testEarlierAppleMapsStepsInEveryLanguage() {
        struct Case {
            let saved: String
            let maneuver: ManeuverV1
            let turn: NavigationTurnV1
            var first = false
        }
        let cases = [
            Case(saved: "Links abbiegen auf Hauptstraße", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .left, street: "Hauptstraße")),
            Case(saved: "Tournez à gauche sur Rue de Rivoli", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .left, street: "Rue de Rivoli")),
            Case(saved: "左转进入中山路", maneuver: .straight, turn: NavigationTurnV1(kind: .left, street: "中山路")),
            Case(saved: "右轉進入中山北路", maneuver: .straight, turn: NavigationTurnV1(kind: .right, street: "中山北路")),
            Case(saved: "Gira a destra su Via Roma", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .right, street: "Via Roma")),
            Case(saved: "Gira a la izquierda por Calle Mayor", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .left, street: "Calle Mayor")),
            Case(saved: "Im Kreisverkehr die zweite Ausfahrt nehmen auf Drove Road", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .roundabout, street: "Drove Road", exit: 2)),
            Case(saved: "Starten auf Saxon Gate West", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .depart, street: "Saxon Gate West"), first: true),
            Case(saved: "Has llegado al destino", maneuver: .arrive, turn: NavigationTurnV1(kind: .arrive)),
            // Wording the readers know, around a name they cannot place.
            Case(saved: "Gire a la izquierda en Calle Mayor", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .straight, verbatim: "Gire a la izquierda en Calle Mayor")),
            Case(saved: "Bei Midsummer Boulevard wenden", maneuver: .uTurn,
                 turn: NavigationTurnV1(kind: .uTurn, verbatim: "Bei Midsummer Boulevard wenden")),
            // Wording no reader knows.
            Case(saved: "Поверните налево на Тверскую улицу", maneuver: .straight,
                 turn: NavigationTurnV1(kind: .straight, verbatim: "Поверните налево на Тверскую улицу")),
            Case(saved: "Svolta a sinistra in Via Roma", maneuver: .left,
                 turn: NavigationTurnV1(kind: .left, verbatim: "Svolta a sinistra in Via Roma"))
        ]
        for item in cases {
            let step = NavigationRouteStepV1(id: 2, geometryStartIndex: item.first ? 0 : 4,
                                             geometryEndIndex: 9, instruction: item.saved,
                                             maneuver: item.maneuver, distanceMeters: 40)
            let turn = step.resolvedTurn
            assertEqual(turn, item.turn, "saved \(item.saved)")
            let guidance = step.guidanceManeuver(for: turn)
            if turn.kind == .left || turn.kind == .right {
                assertEqual(guidance, turn.kind.maneuver, "the decoded turn replaces an old straight arrow")
            }
            assertEqual(step.maneuver, item.maneuver, "guidance does not rewrite the original step")
            let snapshot = NavigationSnapshotV1(
                navigationGeneration: 1, routeID: UUID(), revision: 1, contentHash: nil, currentStepIndex: 1,
                maneuver: guidance, instruction: NavigationInstructionWriterV1.sentence(for: turn, in: .device),
                distanceToManeuverMeters: 120, routeRemainingDistanceMeters: 500, expectedArrival: nil,
                offRouteDistanceMeters: nil, mode: .offline, routeWindow: Data(), turn: turn
            )
            let capabilities = WatchDeviceCapabilitiesV1(featureFlags: 0,
                extendedFeatureFlags: RideBLEGeneratedProtocolV1.extendedDeviceLanguageV1Feature,
                letterSet: .centralEuropean)
            let watchPacket = String(decoding: WatchRidePacketEncoderV1.maneuver(
                snapshot, capabilities: capabilities, maximumBytes: 96), as: UTF8.self)
            let phoneSnapshot = NavigationManeuverSnapshot(
                iconID: guidance.deviceIconID, distance: 120,
                instruction: NavigationEngine.displayInstruction(turn, in: .device), turn: turn
            )
            let phonePacket = String(decoding: NavigationPacketBuilder.data(
                from: phoneSnapshot.packet, maxLength: 96, turn: turn, letterSet: .centralEuropean)!, as: UTF8.self)
            assertEqual(phonePacket, watchPacket, "both writers send the same saved instruction")
            let prefix = "\(guidance.deviceIconID)|120|"
            if let verbatim = item.turn.verbatim {
                for language in NavigationInstructionLanguageV1.allCases {
                    assertEqual(NavigationEngine.displayInstruction(turn, in: language), verbatim,
                                "the iPhone shows \(verbatim) as saved in \(language.rawValue)")
                    assertEqual(NavigationInstructionWriterV1.sentence(for: turn, in: language), verbatim,
                                "the Watch shows and the voice says it in \(language.rawValue)")
                }
                let expected = DeviceText.drawable(verbatim, letterSet: .centralEuropean)
                assert(!expected.isEmpty, "a readable fallback is available")
                assertEqual(watchPacket, prefix + expected, "a saved provider sentence is a single drawable field")
                assertEqual(NavigationInstructionWriterV1.storedSentence(for: turn), item.saved,
                            "and a route saved again keeps the sentence")
                continue
            }
            for language in NavigationInstructionLanguageV1.allCases {
                let sentence = NavigationInstructionWriterV1.sentence(for: turn, in: language)
                assert(!sentence.isEmpty && sentence != NavigationInstructionWriterV1.sentence(
                    for: NavigationTurnV1(kind: .straight), in: language) || item.turn.kind == .straight,
                       "\(item.saved) is not a plain continue in \(language.rawValue): \(sentence)")
                if let street = item.turn.street {
                    assert(sentence.contains(street), "\(item.saved) keeps \(street) in \(language.rawValue): \(sentence)")
                }
            }
            var action = turn
            action.street = nil
            let english = NavigationInstructionWriterV1.sentence(for: action, in: .english)
            let street = turn.street.map { "\u{1F}" + DeviceText.drawable($0, letterSet: .centralEuropean) } ?? ""
            assertEqual(watchPacket, prefix + english + street, "the action and street are distinct fields")
        }
        let stop = NavigationRouteStepV1(id: 1, geometryStartIndex: 0, geometryEndIndex: 1,
            turn: NavigationTurnV1(kind: .arriveAt, place: "Library"), maneuver: .straight, distanceMeters: 60)
        assertEqual(stop.guidanceManeuver(for: stop.resolvedTurn), .straight, "a waypoint stays pass-through")
        let rejoin = stop.with(maneuver: .sharpRight)
        assertEqual(rejoin.guidanceManeuver(for: .init(kind: .rejoinRoute)), .sharpRight,
                    "explicit detour guidance survives")
        let raw = NavigationTurnV1(kind: .straight, verbatim: "Café\u{1f}Go\nПарк")
        let safe = NavigationPacketBuilder.data(from: "1|20|ignored", maxLength: 32, turn: raw, letterSet: .centralEuropean)!
        assertEqual(String(decoding: safe, as: UTF8.self), "1|20|Café Go Park",
                    "a saved provider cannot insert a street separator or a line break")
        let roundabout = NavigationTurnReaderV1.turn(
            fromStored: "Im Kreisverkehr die zweite Ausfahrt nehmen auf Drove Road", maneuver: .straight)
        assertEqual(NavigationInstructionWriterV1.sentence(for: roundabout, in: .english),
                    "At the roundabout, take the second exit onto Drove Road", "the exit is kept")
        assertEqual(NavigationInstructionWriterV1.sentence(for: roundabout, in: .german),
                    "Im Kreisverkehr die zweite Ausfahrt auf Drove Road nehmen", "in German")
    }

    /// The stored walk is in metres whatever the phone that saved it uses;
    /// each reader shows it in its own units.
    static func testStoredWalksDoNotDependOnThePhone() {
        let step = NavigationRouteStepV1(id: 1, geometryStartIndex: 0, geometryEndIndex: 1,
                                         turn: NavigationTurnV1(kind: .left, walkAfterMeters: 143), distanceMeters: 10)
        assertEqual(step.instruction, "Turn left. Walk your bike 140 m", "stored in metres")
        let read = step.resolvedTurn
        assertEqual(read.walkAfterMeters, 140, "read back in metres")
        assertEqual(NavigationInstructionWriterV1.sentence(for: read, in: .english, usesMetricSystem: false),
                    "Turn left. Walk your bike 450 ft", "a US rider reads feet")
        assertEqual(NavigationInstructionWriterV1.sentence(for: read, in: .english, usesMetricSystem: true),
                    "Turn left. Walk your bike 140 m", "a metric rider reads metres")
        assertEqual(NavigationInstructionWriterV1.deviceSentence(for: read, maximumBytes: 63, usesMetricSystem: false),
                    "Turn left. Walk your bike 450 ft", "and so does the Bicino of a US rider")
        let long = NavigationRouteStepV1(id: 1, geometryStartIndex: 0, geometryEndIndex: 1,
                                         turn: NavigationTurnV1(kind: .right, walkBeforeMeters: 1_842), distanceMeters: 10)
        assertEqual(long.instruction, "Walk your bike 1.8 km. Turn right", "kilometres with a decimal point")
        assertEqual(NavigationInstructionWriterV1.sentence(for: long.resolvedTurn, in: .english, usesMetricSystem: false),
                    "Walk your bike 1.1 mi. Turn right", "miles")
        // An earlier app stored the phone's units; they are read as written.
        assertEqual(NavigationTurnReaderV1.turn(fromStored: "Turn left onto Main Street. Walk your bike 450 ft.",
                                                maneuver: .left).walkAfterMeters.map { ($0 * 10).rounded() / 10 },
                    137.2, "feet from an earlier US phone")
    }

    /// What the route service's and Apple Maps' English says is kept as
    /// data: a continue's street, a start's heading and destination, a
    /// ferry's destination, a merge, a U-turn's street and a crossing.
    static func testProviderEnglishKeepsItsMeaning() {
        func mapKit(_ text: String, first: Bool = false) -> NavigationTurnV1 {
            MapKitStepLanguageV1.turn(from: text, isFirstStep: first, isLastStep: false, turnDegrees: nil)
        }
        func english(_ turn: NavigationTurnV1) -> String {
            NavigationInstructionWriterV1.sentence(for: turn, in: .english)
        }
        assertEqual(english(mapKit("Continue on Main Street")), "Continue onto Main Street", "a continue's street")
        assertEqual(mapKit("Head north on Main Street toward Elm Street", first: true),
                    NavigationTurnV1(kind: .depart, street: "Main Street", heading: .north, toward: "Elm Street"),
                    "a start's heading and destination")
        assertEqual(english(mapKit("Head north on Main Street toward Elm Street", first: true)),
                    "Head north on Main Street toward Elm Street", "written as before")
        assertEqual(NavigationInstructionWriterV1.sentence(
            for: mapKit("Head north on Main Street toward Elm Street", first: true), in: .german),
                    "Auf Main Street nach Norden losfahren, Richtung Elm Street", "and in German, Richtung once")
        assertEqual(mapKit("Take the ferry to Central Pier"), NavigationTurnV1(kind: .ferry, place: "Central Pier"),
                    "a ferry's destination")
        assertEqual(english(mapKit("Take the ferry to Central Pier")), "Take the ferry to Central Pier", "written")
        assertEqual(english(mapKit("Merge onto High Street")), "Merge onto High Street", "a merge")
        assertEqual(english(mapKit("Make a U-turn at Midsummer Boulevard")), "Make a U-turn at Midsummer Boulevard",
                    "a U-turn at a crossing street is not onto it")
        assertEqual(NavigationInstructionWriterV1.sentence(for: mapKit("Make a U-turn at Midsummer Boulevard"),
                                                           in: .german), "Bei Midsummer Boulevard wenden", "German")
        assertEqual(mapKit("Use the crosswalk and take a sharp left turn onto Ebertstraße"),
                    NavigationTurnV1(kind: .sharpLeft, street: "Ebertstraße", usesCrosswalk: true), "a crossing")
        assertEqual(english(mapKit("Use the crosswalk and take a sharp left turn onto Ebertstraße")),
                    "Use the crosswalk. Turn sharp left onto Ebertstraße", "said before the turn")
        assertEqual(MapKitStepLanguageV1.roundaboutExit(in: "在环岛处，从第10个出口驶出"), 10, "a tenth exit in Chinese")
        assertEqual(MapKitStepLanguageV1.roundaboutExit(in: "在环岛处，从第1个出口驶出"), 1, "not confused with the first")
        // A route saved by an earlier app reads the same from its English.
        for (old, turn) in [
            ("Head north on Main Street toward Elm Street.",
             NavigationTurnV1(kind: .depart, street: "Main Street", heading: .north, toward: "Elm Street")),
            ("Walk south on the walkway.", NavigationTurnV1(kind: .walk, heading: .south)),
            ("Take the Cacilhas – Cais do Sodré Ferry.",
             NavigationTurnV1(kind: .ferry, street: "Cacilhas – Cais do Sodré Ferry")),
            ("Merge onto High Street.", NavigationTurnV1(kind: .merge, street: "High Street")),
            ("Use the crosswalk and take a sharp left turn onto Ebertstraße",
             NavigationTurnV1(kind: .sharpLeft, street: "Ebertstraße", usesCrosswalk: true))
        ] {
            let step = NavigationRouteStepV1(id: 1, geometryStartIndex: 0, geometryEndIndex: 1, instruction: old,
                                             maneuver: turn.kind.maneuver, distanceMeters: 10)
            assertEqual(step.resolvedTurn, turn, "a saved \(old)")
        }
    }

    /// The app's own stop names are written in the reader's language; a
    /// name the rider gave is kept exactly.
    static func testAppPlaceholderStops() {
        let pin = NavigationTurnV1(kind: .arriveAtDroppedPin)
        assertEqual(NavigationInstructionWriterV1.storedSentence(for: pin), "Arrive at Dropped Pin",
                    "stored as every app version wrote it")
        assertEqual(NavigationInstructionWriterV1.sentence(for: pin, in: .german), "Ankunft: Markierung", "German")
        assertEqual(NavigationInstructionWriterV1.sentence(for: pin, in: .chineseTraditional), "抵達已放置的大頭針",
                    "Traditional Chinese")
        assertEqual(NavigationInstructionWriterV1.sentence(for: NavigationTurnV1(kind: .arriveAtCurrentLocation),
                                                           in: .french), "Arrivée à Position actuelle", "French")
        assertEqual(NavigationInstructionWriterV1.stopName(pin, in: .italian), "Segnaposto", "a skipped stop's name")
        let named = NavigationTurnV1(kind: .arriveAt, place: "dropped pin by the lake")
        assertEqual(NavigationInstructionWriterV1.sentence(for: named, in: .german), "Ankunft: dropped pin by the lake",
                    "a rider's own name is kept as entered")
        assertEqual(NavigationTurnReaderV1.turn(fromStored: "Arrive at Dropped Pin", maneuver: .straight), pin,
                    "an earlier app's stop reads as the placeholder")
    }

    /// The phone shows the whole instruction: distinct roundabout exits and
    /// walk notices, never a cut "At the roundabout, take the se...".
    static func testPhoneShowsWholeInstruction() {
        let second = NavigationTurnV1(kind: .roundabout, street: "Drove Road", exit: 2)
        let seventh = NavigationTurnV1(kind: .roundabout, street: "Drove Road", exit: 7)
        assertEqual(NavigationEngine.displayInstruction(second, in: .english),
                    "At the roundabout, take the second exit onto Drove Road", "the second exit, whole")
        assertEqual(NavigationEngine.displayInstruction(seventh, in: .english),
                    "At the roundabout, take the seventh exit onto Drove Road", "the seventh exit, whole")
        let walk = NavigationTurnV1(kind: .left, street: "Avenida Infante Dom Henrique", walkAfterMeters: 140)
        let distance = NavigationInstructionWriterV1.riderUsesMetricSystem ? "140 m" : "450 ft"
        assertEqual(NavigationEngine.displayInstruction(walk, in: .german),
                    "Links abbiegen auf Avenida Infante Dom Henrique. Fahrrad \(distance) schieben", "with the walk")
        assertEqual(NavigationEngine.displayInstruction(NavigationTurnV1(kind: .straight, street: "Main Street"),
                                                        in: .english), "Main Street", "a plain continue: its street")
    }

    /// The packet the phone writes to the Bicino, at 96
    /// bytes and at a short negotiated write length.
    static func testDevicePacketsKeepTheManeuver() {
        func packet(_ turn: NavigationTurnV1, maxLength: Int) -> String {
            let snapshot = NavigationManeuverSnapshot(
                iconID: turn.kind.maneuver.deviceIconID, distance: 120,
                instruction: NavigationEngine.displayInstruction(turn, in: .device), turn: turn
            )
            let data = NavigationPacketBuilder.data(from: snapshot.packet, maxLength: maxLength, turn: snapshot.turn)!
            assert(data.count <= maxLength, "the packet fits \(maxLength) bytes")
            return String(decoding: data, as: UTF8.self)
        }
        let longStreet = "Avenida Infante Dom Henrique Marginal de Lisboa"
        for (exit, word) in [(2, "second"), (7, "seventh")] {
            let turn = NavigationTurnV1(kind: .roundabout, street: longStreet, exit: exit)
            let full = packet(turn, maxLength: 96)
            assert(full.hasPrefix("\(ManeuverV1.roundabout.deviceIconID)|120|At the roundabout, take the \(word) exit\u{1F}Av"),
                   "exit \(exit) survives, the street is cut: \(full)")
            assert(full.split(separator: "\u{1F}").count == 2, "two separate parts")
            let short = packet(turn, maxLength: 50)
            assert(short.contains("At the roundabout, take the \(word) exit"),
                   "a short write keeps the exit ahead of the street: \(short)")
        }
        let walk = NavigationTurnV1(kind: .left, street: longStreet, walkAfterMeters: 140)
        let metric = NavigationInstructionWriterV1.riderUsesMetricSystem
        let walkDistance = metric ? "140 m" : "450 ft"
        let shortDistance = metric ? "60 m" : "200 ft"
        let walkPacket = packet(walk, maxLength: 96)
        assert(walkPacket.contains("Turn left. Walk your bike \(walkDistance)\u{1F}Av"),
               "the walk notice outlasts the street: \(walkPacket)")
        let spelled = packet(NavigationTurnV1(kind: .right, street: "Straße des 17. Juni", walkAfterMeters: 60), maxLength: 96)
        assert(spelled.hasSuffix("Turn right. Walk your bike \(shortDistance)\u{1F}Strasse des 17. Juni"),
               "spelled for the Bicino's fonts: \(spelled)")
        let fixed = NavigationPacketBuilder.data(from: "1|0|" + String(repeating: "x", count: 130), maxLength: 256)!
        assertEqual(fixed.count, 4 + 120, "a fixed text is cut at 120 bytes")
    }

    /// The Watch writes the same packet itself, within what its BLE write
    /// length leaves; a cut never splits a character.
    static func testWatchPacketsFitTheWriteLength() {
        let current = WatchDeviceCapabilitiesV1(featureFlags: 0,
            extendedFeatureFlags: RideBLEGeneratedProtocolV1.extendedDeviceLanguageV1Feature,
            letterSet: .centralEuropean)
        func snapshot(_ turn: NavigationTurnV1) -> NavigationSnapshotV1 {
            NavigationSnapshotV1(
                navigationGeneration: 1, routeID: UUID(), revision: 1, contentHash: nil, currentStepIndex: 0,
                maneuver: turn.kind.maneuver,
                instruction: NavigationInstructionWriterV1.sentence(for: turn, in: .device),
                distanceToManeuverMeters: 80, routeRemainingDistanceMeters: 500, expectedArrival: nil,
                offRouteDistanceMeters: nil, mode: .offline, routeWindow: Data(), turn: turn
            )
        }
        for (exit, word) in [(2, "second"), (7, "seventh")] {
            let turn = NavigationTurnV1(kind: .roundabout, street: "Avenida Infante Dom Henrique Marginal", exit: exit)
            let text = String(decoding: WatchRidePacketEncoderV1.maneuver(snapshot(turn), capabilities: current), as: UTF8.self)
            assert(text.contains("take the \(word) exit\u{1F}Av"), "Watch exit \(exit): \(text)")
            let short = WatchRidePacketEncoderV1.maneuver(snapshot(turn), capabilities: current, maximumBytes: 48)
            assert(short.count <= 48 && String(decoding: short, as: UTF8.self).contains("take the \(word) exit"),
                   "a short write length keeps the exit")
        }
        for language in RideBLEDeviceLanguageV1.allCases {
            let data = Data("CAP2".utf8) + Data([1,0,0,0,0,3,4,0,64,0,0,7,5,1,127,0,language.rawValue,2])
            let capabilities = WatchDeviceCapabilitiesV1.decode(data)!
            let turn = NavigationTurnV1(kind: .roundabout, street: "Łódzka Straße", exit: 7)
            let watch = WatchRidePacketEncoderV1.maneuver(snapshot(turn), capabilities: capabilities)
            let phone = NavigationPacketBuilder.data(from: "\(turn.kind.maneuver.deviceIconID)|80|ignored",
                maxLength: 256, turn: turn, letterSet: .centralEuropean, language: language)!
            assertEqual(watch, phone, "phone and Watch use the same device language")
            let locale = NavigationInstructionLanguageV1(rawValue: language.code)!
            let action = NavigationInstructionWriterV1.sentence(for: .init(kind: .roundabout, exit: 7), in: locale)
            assert(String(decoding: phone, as: UTF8.self).hasSuffix("|\(action)\u{1F}Łódzka Straße"),
                   "template glyphs survive while the name keeps its accents in \(locale)")

            let stay = NavigationTurnV1(kind: .keepRight, street: "Łódzka Straße", staysOnStreet: true)
            let keep = WatchRidePacketEncoderV1.maneuver(snapshot(stay), capabilities: capabilities)
            let mobile = NavigationPacketBuilder.data(from: "\(stay.kind.maneuver.deviceIconID)|80|ignored",
                maxLength: 256, turn: stay, letterSet: .centralEuropean, language: language)!
            assertEqual(keep, mobile, "the phone and Watch both keep the same road")
            let prompt = NavigationInstructionWriterV1.sentence(
                for: .init(kind: .keepRight, staysOnStreet: true), in: locale)
            assert(String(decoding: keep, as: UTF8.self).hasSuffix("|\(prompt)\u{1F}Łódzka Straße"),
                   "only the action and road qualifier precede the street in \(locale)")
        }
        let stay = NavigationTurnV1(kind: .keepRight, street: "Main Street", staysOnStreet: true)
        let short = WatchRidePacketEncoderV1.maneuver(snapshot(stay), capabilities: current, maximumBytes: 15)
        assert(String(decoding: short, as: UTF8.self).hasSuffix("|Keep right"),
               "a short packet keeps the whole maneuver before the road qualifier")
        let chinese = NavigationTurnV1(kind: .left, street: "中山北路二段一百二十三号附近的自行车道入口", walkAfterMeters: 200)
        for limit in 20...96 {
            let data = WatchRidePacketEncoderV1.maneuver(snapshot(chinese), capabilities: current, maximumBytes: limit)
            assert(data.count <= limit, "within \(limit) bytes")
            assert(String(data: data, encoding: .utf8) != nil, "valid UTF-8 at \(limit) bytes")
        }
        let roomy = String(decoding: WatchRidePacketEncoderV1.maneuver(snapshot(chinese), capabilities: current, maximumBytes: 96), as: UTF8.self)
        let distance = NavigationInstructionWriterV1.riderUsesMetricSystem ? "200 m" : "650 ft"
        assert(roomy.contains(". Walk your bike \(distance)\u{1F}"), "the walk notice outlasts the street: \(roomy)")
    }

    /// Archives written by main's code (before this change) and by this
    /// code, from the same inputs (`ios-app/scripts/check-route-archive-
    /// compatibility.py`). This code reads both; its archives have only
    /// fields main's archives have, so main's decoder recomputes the same
    /// hash (the script runs main's decoder on them).
    static func testArchivesStayReadableByEveryVersion() {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("protocol/fixtures/route-archive-v1")
        let now = Date(timeIntervalSince1970: 1_765_500_000)
        func keyPaths(_ value: Any, _ path: String = "") -> Set<String> {
            if let object = value as? [String: Any] {
                return object.reduce(into: Set<String>()) { result, entry in
                    result.insert(path + "/" + entry.key)
                    result.formUnion(keyPaths(entry.value, path + "/" + entry.key))
                }
            }
            if let array = value as? [Any] {
                return array.reduce(into: Set<String>()) { $0.formUnion(keyPaths($1, path + "[]")) }
            }
            return []
        }
        for name in ["imported-gpx.json", "saved-route.json"] {
            let main = try! Data(contentsOf: directory.appendingPathComponent("main-" + name))
            let new = try! Data(contentsOf: directory.appendingPathComponent("new-" + name))
            for (writer, data) in [("main", main), ("new", new)] {
                let archive = try? NavigationRouteArchiveV1.decode(data, purpose: .offlineNavigation, now: now)
                assert(archive != nil, "\(writer)-\(name) passes this version's integrity check")
                for step in archive?.storedRoute.steps ?? [] {
                    assert(!step.instruction.isEmpty, "\(writer)-\(name) step \(step.id) has its sentence")
                    _ = step.resolvedTurn
                }
            }
            if name == "imported-gpx.json",
               let steps = try? NavigationRouteArchiveV1.decode(new, purpose: .offlineNavigation, now: now)
                .storedRoute.steps {
                // Stored in quotation marks, which main's reader accepts too.
                assertEqual(steps.map(\.resolvedTurn), [
                    NavigationTurnV1(kind: .continueTo, place: "Praça do Comércio"),
                    NavigationTurnV1(kind: .continueTo, place: "Rua Dr. Silva Jr."),
                    NavigationTurnV1(kind: .arriveAt, place: "Dropped Pin")
                ], "the GPX route's names read back exactly")
            }
            let mainKeys = keyPaths(try! JSONSerialization.jsonObject(with: main))
            let newKeys = keyPaths(try! JSONSerialization.jsonObject(with: new))
            assert(newKeys.isSubset(of: mainKeys),
                   "new-\(name) has no field main's reader drops: \(newKeys.subtracting(mainKeys).sorted())")
        }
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
