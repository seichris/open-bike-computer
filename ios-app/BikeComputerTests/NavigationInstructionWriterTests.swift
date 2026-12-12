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
        testStoredSentencesReadBackExactly()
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

    /// Steps saved before steps carried data are read from their English.
    static func testEnglishReader() {
        func read(_ text: String, _ maneuver: ManeuverV1) -> NavigationTurnV1 {
            NavigationTurnReaderV1.turn(fromEnglish: text, maneuver: maneuver)
        }
        assertEqual(read("Turn left onto Avebury Boulevard", .left),
                    NavigationTurnV1(kind: .left, street: "Avebury Boulevard"), "onto")
        assertEqual(read("Keep left to stay on شارع الدرار.", .slightLeft),
                    NavigationTurnV1(kind: .keepLeft, street: "شارع الدرار"), "Valhalla keep left")
        assertEqual(read("Bear right toward Al Safa Street.", .slightRight),
                    NavigationTurnV1(kind: .bearRight, toward: "Al Safa Street"), "a sign's destination is not a street")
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
        assertEqual(read("Make a U-turn at Midsummer Boulevard.", .uTurn),
                    NavigationTurnV1(kind: .uTurn, street: "Midsummer Boulevard"), "the street of a U-turn")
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
        assert(!oldJSON.contains("\"turn\""), "steps store no data beside their sentence")
        assert(!NavigationTurnV1(kind: .left, walkAfterMeters: -1).isValid, "negative walks are invalid")
        assertEqual(NavigationTurnV1(kind: .roundabout, exit: 12).exit, nil, "exits beyond ten are dropped")
        assertEqual(NavigationTurnV1(kind: .left, street: "  ").street, nil, "a blank street is none")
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
                                        place: [.arriveAt, .continueTo, .ferry].contains(kind) ? "Café Nero" : nil,
                                        heading: heading, toward: toward, usesCrosswalk: crosswalk,
                                        walkBeforeMeters: walks.0, walkAfterMeters: walks.1
                                    )
                                    let stored = NavigationInstructionWriterV1.storedSentence(for: turn)
                                    let read = NavigationTurnReaderV1.turn(fromEnglish: stored, maneuver: kind.maneuver)
                                    assertEqual(NavigationInstructionWriterV1.storedSentence(for: read), stored,
                                                "\(stored) reads back to the same sentence")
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
        assertEqual(NavigationTurnReaderV1.turn(fromEnglish: "Turn left onto Main Street. Walk your bike 450 ft.",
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
                    "Auf Main Street Richtung Norden losfahren, Richtung Elm Street", "and in German")
        assertEqual(mapKit("Take the ferry to Central Pier"), NavigationTurnV1(kind: .ferry, place: "Central Pier"),
                    "a ferry's destination")
        assertEqual(english(mapKit("Take the ferry to Central Pier")), "Take the ferry to Central Pier", "written")
        assertEqual(english(mapKit("Merge onto High Street")), "Merge onto High Street", "a merge")
        assertEqual(english(mapKit("Make a U-turn at Midsummer Boulevard")), "Make a U-turn onto Midsummer Boulevard",
                    "a U-turn's street")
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
        assertEqual(NavigationTurnReaderV1.turn(fromEnglish: "Arrive at Dropped Pin", maneuver: .straight), pin,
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
        assertEqual(NavigationEngine.displayInstruction(walk, in: .german),
                    "Links abbiegen auf Avenida Infante Dom Henrique. Fahrrad 140 m schieben", "with the walk")
        assertEqual(NavigationEngine.displayInstruction(NavigationTurnV1(kind: .straight, street: "Main Street"),
                                                        in: .english), "Main Street", "a plain continue: its street")
    }

    /// The packet the phone writes to the Bicino, at the protocol's 96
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
            assert(full.hasPrefix("\(ManeuverV1.roundabout.deviceIconID)|120|At the roundabout, take the \(word) exit onto Av"),
                   "exit \(exit) survives, the street is cut: \(full)")
            assert(full.split(separator: "|")[2].utf8.count <= 63, "63 bytes of instruction")
            let short = packet(turn, maxLength: 50)
            assert(short.hasSuffix("At the roundabout, take the \(word) exit"),
                   "a short write keeps the exit and drops the street: \(short)")
        }
        let walk = NavigationTurnV1(kind: .left, street: longStreet, walkAfterMeters: 140)
        let walkPacket = packet(walk, maxLength: 96)
        assert(walkPacket.hasSuffix(". Walk your bike 140 m") && walkPacket.contains("Turn left onto Av"),
               "the walk notice outlasts the street: \(walkPacket)")
        let spelled = packet(NavigationTurnV1(kind: .right, street: "Straße des 17. Juni", walkAfterMeters: 60), maxLength: 96)
        assert(spelled.hasSuffix("Turn right onto Strasse des 17. Juni. Walk your bike 60 m"),
               "spelled for the Bicino's fonts: \(spelled)")
        let fixed = NavigationPacketBuilder.data(from: "1|0|" + String(repeating: "x", count: 80), maxLength: 96)!
        assertEqual(fixed.count, 4 + 63, "a fixed text is cut at 63 bytes")
    }

    /// The Watch writes the same packet itself, within what its BLE write
    /// length leaves; a cut never splits a character.
    static func testWatchPacketsFitTheWriteLength() {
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
            let text = String(decoding: WatchRidePacketEncoderV1.maneuver(snapshot(turn)), as: UTF8.self)
            assert(text.contains("take the \(word) exit onto Av"), "Watch exit \(exit): \(text)")
            let short = WatchRidePacketEncoderV1.maneuver(snapshot(turn), maximumBytes: 48)
            assert(short.count <= 48 && String(decoding: short, as: UTF8.self).hasSuffix("take the \(word) exit"),
                   "a short write length keeps the exit")
        }
        let chinese = NavigationTurnV1(kind: .left, street: "中山北路二段一百二十三号附近的自行车道入口", walkAfterMeters: 200)
        for limit in 20...96 {
            let data = WatchRidePacketEncoderV1.maneuver(snapshot(chinese), maximumBytes: limit)
            assert(data.count <= limit, "within \(limit) bytes")
            assert(String(data: data, encoding: .utf8) != nil, "valid UTF-8 at \(limit) bytes")
        }
        let roomy = String(decoding: WatchRidePacketEncoderV1.maneuver(snapshot(chinese), maximumBytes: 96), as: UTF8.self)
        assert(roomy.hasSuffix(". Walk your bike 200 m"), "the walk notice outlasts the street: \(roomy)")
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
