import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: UInt = #line) {
    if actual != expected {
        failures += 1
        print("FAIL line \(line): \(message): got \(actual), expected \(expected)")
    }
}

private nonisolated let rideStart = Date(timeIntervalSince1970: 1_797_000_000)

private nonisolated func at(_ seconds: TimeInterval) -> Date { rideStart.addingTimeInterval(seconds) }

private nonisolated func sampleRide() -> StravaRideUploadRide {
    var ride = StravaRideUploadRide(
        workoutID: UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!,
        startDate: rideStart, endDate: at(120), activeDuration: 90,
        distanceMeters: 500, activeKilocalories: 12.4
    )
    ride.pauses = [DateInterval(start: at(40), duration: 30)]
    ride.locations = (0...120).map {
        .init(time: at(Double($0)), latitude: 1.3 + Double($0) * 1e-5, longitude: 103.8, altitudeMeters: 10)
    }
    ride.heartRates = stride(from: 0, through: 120, by: 5).map {
        .init(time: at(Double($0)), beatsPerMinute: 100 + Double($0) / 10)
    }
    ride.distances = [
        .init(start: rideStart, end: at(40), meters: 200),
        .init(start: at(70), end: at(120), meters: 300),
    ]
    return ride
}

private func text(_ data: Data?) -> String { data.flatMap { String(data: $0, encoding: .utf8) } ?? "" }

private func count(_ needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

/// Scripted stand-ins for Health, Bicino's server and Strava.
private nonisolated final class UploadWorld: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = rideStart.addingTimeInterval(700)
    private var _ride: Result<StravaRideUploadRide, StravaRideUploadSourceError> = .success(sampleRide())
    private var _token: Result<String, StravaRideUploadTokenError> = .success("token")
    private var _answers: [Result<StravaRideUploadResponse, StravaRideUploadTransportError>] = []
    private var _requests: [(request: URLRequest, body: Data?, savedState: StravaRideUploadState?)] = []
    private var _saved: StravaRideUploadLedger?
    private var _creator = StravaRideCreator.bicinoOne

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var now: Date {
        get { locked { _now } }
        set { locked { _now = newValue } }
    }
    var ride: Result<StravaRideUploadRide, StravaRideUploadSourceError> {
        get { locked { _ride } }
        set { locked { _ride = newValue } }
    }
    var token: Result<String, StravaRideUploadTokenError> {
        get { locked { _token } }
        set { locked { _token = newValue } }
    }
    var creator: StravaRideCreator {
        get { locked { _creator } }
        set { locked { _creator = newValue } }
    }
    var requests: [(request: URLRequest, body: Data?, savedState: StravaRideUploadState?)] {
        locked { _requests }
    }
    var saved: StravaRideUploadLedger? { locked { _saved } }

    func answer(_ status: Int, _ json: String, retryAfter: String? = nil) {
        locked { _answers.append(.success(.init(status: status, retryAfter: retryAfter, body: Data(json.utf8)))) }
    }
    func fail(_ error: StravaRideUploadTransportError) { locked { _answers.append(.failure(error)) } }

    func environment(for workoutID: UUID) -> StravaRideUploadEnvironment {
        StravaRideUploadEnvironment(
            now: { self.now },
            ride: { _ in try self.ride.get() },
            accessToken: { try self.token.get() },
            send: { request, body in
                try self.locked {
                    self._requests.append((request, body, self._saved?[workoutID]?.state))
                    guard !self._answers.isEmpty else { throw StravaRideUploadTransportError.noAnswer }
                    return self._answers.removeFirst()
                }.get()
            },
            creator: { _, _ in self.creator },
            save: { ledger in self.locked { self._saved = ledger } }
        )
    }
}

private func ledgerWithOneRide(_ id: UUID) -> StravaRideUploadLedger {
    var ledger = StravaRideUploadLedger()
    var settings = StravaRideUploadSettings()
    settings.enabledSince = at(-60)
    ledger.note([.init(workoutID: id, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500)],
                settings: settings, now: at(700))
    return ledger
}

@main
struct StravaRideUploadTests {
    static func main() async {
        await testRunnerSendsOnceAndFollowsStravaToTheActivity()
        await testRunnerNeverRepeatsAnUnansweredUpload()
        await testRunnerWaitsForHealthStravaPermissionAndTheRoute()
        await testTransportOnlyTalksToStravaAndKnowsWhatWasNotSent()
        testTokenAnswerIsCheckedAndNeverPrintedOrStored()
        testStoreKeepsUploadOffWhenItsFileIsUnusable()
        testSegmentsFollowPausesAndDropBadPoints()
        testTCXCarriesTheDeviceNameAndHealthTotals()
        testGPXAndRidesWithoutARoute()
        testTimestampsAndNumbersIgnoreTheRegion()
        testGzipRoundTrip()
        testLedgerOnlyTakesRidesAfterUploadWasTurnedOn()
        testLedgerNeverResendsARideWithoutAnAnswer()
        testLedgerRouteWaitAndPostponement()
        testConnectionLogDecidesTheDeviceName()
        testUploadRequestAndBody()
        testOutcomes()
        if failures > 0 {
            print("\(failures) Strava ride upload check(s) failed")
            exit(1)
        }
        print("Strava ride upload tests passed")
    }

    static func testRunnerSendsOnceAndFollowsStravaToTheActivity() async {
        let id = sampleRide().workoutID
        let world = UploadWorld()
        var ledger = ledgerWithOneRide(id)
        let environment = world.environment(for: id)
        world.answer(201, #"{"id":16486788,"error":null,"status":"Your activity is still being processed.","activity_id":null}"#)

        let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expect(blocker == nil, "nothing in the way")
        expectEqual(ledger[id]?.state, .accepted, "Strava took the file")
        expectEqual(ledger[id]?.uploadID, 16_486_788, "and named the upload")
        expectEqual(ledger[id]?.creator, .bicinoOne, "sent with the device name")
        expectEqual(world.requests.count, 1, "one request")
        let upload = world.requests[0]
        expectEqual(upload.savedState, .sending, "the ride was stored as sending before the file left")
        expectEqual(upload.request.httpMethod, "POST", "an upload")
        expectEqual(upload.request.value(forHTTPHeaderField: "Authorization"), "Bearer token", "with the rider's token")
        let body = String(decoding: upload.body ?? Data(), as: UTF8.self)
        expect(body.contains("bicino-0a1b2c3d-0000-4000-8000-00000000abcd"), "named after Health's workout")
        expect(body.contains("\r\n\r\ntcx.gz\r\n"), "as a compressed TCX file")
        expectEqual(world.saved, ledger, "every change is stored")

        // Too early to ask; then Strava is still busy; then the activity is there.
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(world.requests.count, 1, "Strava gets a few seconds first")
        world.now = at(710)
        world.answer(200, #"{"id":16486788,"error":null,"status":"Your activity is still being processed.","activity_id":null}"#)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(world.requests.last?.request.url?.absoluteString,
                    "https://www.strava.com/api/v3/uploads/16486788", "asks about that upload")
        expectEqual(ledger[id]?.state, .accepted, "still processing")
        world.now = at(780)
        world.answer(200, #"{"id":16486788,"error":null,"status":"Your activity is ready.","activity_id":21299036787}"#)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(ledger[id]?.state, .done, "done")
        expectEqual(ledger[id]?.activityID, 21_299_036_787, "with the activity")

        world.now = at(90_000)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        await StravaRideUploadRunner.advance(id, in: &ledger, environment: environment)
        expectEqual(world.requests.count, 3, "a finished ride causes no more requests")
        expectEqual(world.requests.filter { $0.request.httpMethod == "POST" }.count, 1, "and was sent exactly once")
    }

    static func testRunnerNeverRepeatsAnUnansweredUpload() async {
        let id = sampleRide().workoutID
        for (label, script) in [
            ("no answer", { (world: UploadWorld) in world.fail(.noAnswer) }),
            ("a gateway error", { (world: UploadWorld) in world.answer(502, "<html>") }),
            ("an unreadable success", { (world: UploadWorld) in world.answer(201, "<html>") }),
        ] as [(String, (UploadWorld) -> Void)] {
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(id)
            let environment = world.environment(for: id)
            script(world)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            expectEqual(ledger[id]?.state, .checkStrava, "\(label): the ride may be on Strava")
            world.now = at(900_000)
            world.answer(201, #"{"id":1,"activity_id":null}"#)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            await StravaRideUploadRunner.advance(id, in: &ledger, environment: environment)
            expectEqual(world.requests.count, 1, "\(label): never sent again unasked")

            // The rider asks; Strava answers that it has the ride already.
            expect(ledger.requestByRider(id, now: world.now), "\(label): the rider may ask")
            let fresh = UploadWorld()
            fresh.now = world.now
            fresh.answer(201, #"{"id":2,"error":"ride.tcx.gz duplicate of activity 21234316","activity_id":null}"#)
            await StravaRideUploadRunner.advance(id, in: &ledger, environment: fresh.environment(for: id))
            expectEqual(ledger[id]?.state, .done, "\(label): Strava's duplicate answer settles it")
            expectEqual(ledger[id]?.activityID, 21_234_316, "\(label): with the existing activity")
        }

        // Requests that provably created nothing are repeated later, unasked.
        for (label, script, wait) in [
            ("not sent", { (world: UploadWorld) in world.fail(.notSent) }, 600.0),
            ("Strava failed", { (world: UploadWorld) in world.answer(503, "{}") }, 1_800.0),
            ("rate limited", { (world: UploadWorld) in world.answer(429, "{}", retryAfter: "120") }, 120.0),
        ] as [(String, (UploadWorld) -> Void, TimeInterval)] {
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(id)
            let environment = world.environment(for: id)
            script(world)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            expectEqual(ledger[id]?.state, .pending, "\(label): nothing reached Strava")
            world.now = at(700 + wait - 1)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            expectEqual(world.requests.count, 1, "\(label): not before its time")
            world.now = at(700 + wait + 1)
            world.answer(201, #"{"id":3,"activity_id":4}"#)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            expectEqual(ledger[id]?.state, .done, "\(label): then sent")
        }
    }

    static func testRunnerWaitsForHealthStravaPermissionAndTheRoute() async {
        let id = sampleRide().workoutID
        let world = UploadWorld()
        var ledger = ledgerWithOneRide(id)
        let environment = world.environment(for: id)

        world.ride = .failure(.phoneLocked)
        var blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(blocker, .phoneLocked, "Health is closed while the phone is locked")
        expectEqual(ledger[id]?.state, .pending, "the ride simply waits")
        expectEqual(ledger[id]?.attempts, 0, "and no attempt is counted")

        var withoutRoute = sampleRide()
        withoutRoute.locations = []
        world.ride = .success(withoutRoute)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(ledger[id]?.state, .waitingForRoute, "Health has not delivered the route yet")
        expect(world.requests.isEmpty, "nothing is sent without it")

        world.now = at(120 + 6 * 3_600 + 1)
        world.token = .failure(.permissionNeeded)
        blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(blocker, .permissionNeeded, "the rider has to allow uploads")
        expectEqual(ledger[id]?.state, .waitingForRoute, "the ride keeps waiting")
        expect(world.requests.isEmpty, "and nothing is sent without a token")

        world.now = at(120 + 7 * 3_600)
        world.token = .success("token")
        world.creator = .appOnly
        world.answer(201, #"{"id":8,"activity_id":9}"#)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(ledger[id]?.state, .done, "after six hours the ride goes without a route")
        expectEqual(ledger[id]?.creator, .appOnly, "and without a device name when no Bicino was connected")

        var gone = ledgerWithOneRide(id)
        world.ride = .failure(.workoutMissing)
        world.now = at(700)
        await StravaRideUploadRunner.runAutomaticWork(on: &gone, environment: environment)
        expectEqual(gone[id]?.state, .failed, "a ride deleted from Health cannot be sent")

        var refusedByStrava = ledgerWithOneRide(id)
        world.ride = .success(sampleRide())
        world.answer(401, #"{"message":"Authorization Error"}"#)
        blocker = await StravaRideUploadRunner.runAutomaticWork(on: &refusedByStrava, environment: environment)
        expectEqual(blocker, .permissionNeeded, "Strava no longer accepts the token")
        expectEqual(refusedByStrava[id]?.state, .pending, "Strava took nothing, so the ride waits")
    }

    static func testTransportOnlyTalksToStravaAndKnowsWhatWasNotSent() async {
        typealias Transport = StravaRideUploadTransport
        for code in [URLError.Code.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
                     .dnsLookupFailed, .dataNotAllowed, .secureConnectionFailed] {
            expectEqual(Transport.failure(for: URLError(code)), .notSent, "\(code.rawValue) ends before a request is written")
        }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .badServerResponse, .unknown] {
            expectEqual(Transport.failure(for: URLError(code)), .noAnswer, "\(code.rawValue) may have reached Strava")
        }
        expectEqual(Transport.failure(for: CocoaError(.fileNoSuchFile)), .noAnswer, "an unknown failure is not proof")

        let send = Transport.send(using: Transport.makeSession())
        for address in ["http://www.strava.com/api/v3/uploads", "https://strava.example/api/v3/uploads",
                        "https://www.strava.com.example/api/v3/uploads"] {
            var request = URLRequest(url: URL(string: address)!)
            request.setValue("Bearer token", forHTTPHeaderField: "Authorization")
            do {
                _ = try await send(request, Data())
                expect(false, "\(address) must not be contacted")
            } catch {
                expectEqual(error as? StravaRideUploadTransportError, .notSent, "\(address) is refused before sending")
            }
        }
    }

    static func testTokenAnswerIsCheckedAndNeverPrintedOrStored() {
        let now = at(0)
        func token(_ type: String = "Bearer", _ value: String = String(repeating: "a1", count: 20),
                   expiresIn seconds: TimeInterval = 6 * 3_600) -> StravaRideUploadToken? {
            StravaRideUploadToken.validated(
                tokenType: type, accessToken: value, expiresAt: now.addingTimeInterval(seconds), now: now
            )
        }
        expectEqual(token()?.accessToken, String(repeating: "a1", count: 20), "a plain token is accepted")
        expect(token("bearer") == nil && token("Basic") == nil, "only a Bearer token")
        expect(token(expiresIn: 30) == nil, "one about to expire is of no use")
        expect(token(expiresIn: -5) == nil, "nor one that has expired")
        expect(token(expiresIn: 8 * 3_600) == nil, "Strava's tokens never last that long")
        for bad in ["", "short", "has space in it 1234567", "line\nbreak-1234567890", "quote\"1234567890123456",
                    String(repeating: "a", count: 513)] {
            expect(token("Bearer", bad) == nil, "\(bad.prefix(12)) cannot go into a request header")
        }
        let printed = token().map { "\($0) \(String(reflecting: $0))" } ?? ""
        expect(!printed.contains("a1a1"), "the token is never printed")

        // Nothing that is written to disk knows about tokens.
        for file in ["StravaRideUploadStore.swift", "StravaRideUploadLedger.swift"] {
            let source = (try? String(
                contentsOfFile: "ios-app/BikeComputer/BikeComputer/Services/" + file, encoding: .utf8
            )) ?? "token"
            expect(!source.lowercased().contains("token"), "\(file) stores no token")
        }
    }

    static func testStoreKeepsUploadOffWhenItsFileIsUnusable() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("strava-ride-upload-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StravaRideUploadStore(fileURL: directory.appendingPathComponent("nested/state.json"))
        expectEqual(try? store.load(), StravaRideUploadStoredState(), "nothing stored yet")
        expectEqual((try? store.load())?.settings.automatic, false, "upload starts turned off")

        var state = StravaRideUploadStoredState()
        state.settings.automatic = true
        state.settings.enabledSince = at(0.125)
        state.settings.minimumDistanceMeters = 1_000
        let id = UUID()
        state.ledger.note(
            [.init(workoutID: id, startDate: at(10), endDate: at(700), activeDuration: 600, distanceMeters: 4_000)],
            settings: state.settings, now: at(800)
        )
        state.ledger.apply(.sendStarted(creator: .bicinoOne), to: id, now: at(800))
        state.connections.noteConnected(firmwareTarget: "WAVESHARE_AMOLED_175", at: at(20))
        do {
            try store.save(state)
            expectEqual(try store.load(), state, "comes back as stored")
            state.ledger.apply(.finished(activityID: 5), to: id, now: at(900))
            try store.save(state)
            expectEqual(try store.load().ledger[id]?.state, .done, "a later save replaces the earlier one")

            try Data("{".utf8).write(to: store.fileURL)
            expectEqual(try store.load(), StravaRideUploadStoredState(),
                        "a damaged file means upload is off, not that every ride is new")
            try store.erase()
            try store.erase()
            expect(!FileManager.default.fileExists(atPath: store.fileURL.path), "erased")
        } catch {
            expect(false, "store failed: \(error)")
        }

        // A file that is there but cannot be opened is not an empty store.
        let blocked = StravaRideUploadStore(fileURL: directory)
        do {
            _ = try blocked.load()
            expect(false, "an unreadable file must not look empty")
        } catch {
            expectEqual(error as? StravaRideUploadStoreError, .locked, "reported as locked")
        }
    }

    static func testSegmentsFollowPausesAndDropBadPoints() {
        var ride = sampleRide()
        var segments = StravaRideFileWriter.segments(for: ride)
        expectEqual(segments.map(\.count), [40, 51], "one segment on each side of the pause")
        expectEqual(segments[0].last?.time, at(39), "nothing from inside the pause")
        expectEqual(segments[1].first?.time, at(70), "riding resumes where the pause ends")
        expectEqual(segments[0].first?.distanceMeters, 0, "distance starts at zero")
        expectEqual(segments[0].last?.distanceMeters, 195, "distance follows Health between samples")
        expectEqual(segments[1].first?.distanceMeters, 200, "no distance is gained while paused")
        expectEqual(segments[1].last?.distanceMeters, 500, "distance ends at Health's total")
        expectEqual(segments[0][3].heartRate, 101, "nearest heart rate within ten seconds")

        ride.locations.append(.init(time: at(-5), latitude: 1.3, longitude: 103.8))
        ride.locations.append(.init(time: at(500), latitude: 1.3, longitude: 103.8))
        ride.locations.append(.init(time: at(10), latitude: 1.4, longitude: 103.8))
        ride.locations.append(.init(time: at(11.5), latitude: .nan, longitude: 103.8))
        ride.locations.append(.init(time: at(12.5), latitude: 0, longitude: 0))
        ride.locations.append(.init(time: at(13.5), latitude: 91, longitude: 103.8))
        segments = StravaRideFileWriter.segments(for: ride)
        expectEqual(segments.map(\.count), [40, 51], "points outside the ride, repeated or invalid are dropped")

        ride.heartRates = [.init(time: at(0), beatsPerMinute: 120)]
        segments = StravaRideFileWriter.segments(for: ride)
        expectEqual(segments[0][10].heartRate, 120, "a sample ten seconds away still counts")
        expectEqual(segments[0][11].heartRate, nil, "a sample further away does not")

        // The same stretch reported by two sources is counted once.
        ride.distances.append(.init(start: at(10), end: at(30), meters: 100))
        expectEqual(
            StravaRideFileWriter.segments(for: ride)[1].last?.distanceMeters, 500,
            "overlapping distance samples do not add up twice"
        )
    }

    static func testTCXCarriesTheDeviceNameAndHealthTotals() {
        let ride = sampleRide()
        let tcx = text(StravaRideFileWriter.document(for: ride, format: .tcx, creator: .bicinoOne))
        expect(tcx.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<TrainingCenterDatabase "), "TCX header")
        expect(tcx.contains("<Activity Sport=\"Biking\">"), "Strava reads the sport from the activity")
        expect(tcx.contains("<Creator xsi:type=\"Device_t\"><Name>Bicino One</Name>"),
               "the creator name is what Strava shows as the device")
        expect(tcx.contains("<Id>2026-12-11T14:40:00.000Z</Id>"), "activity id is the start time")
        expect(tcx.contains("<TotalTimeSeconds>90.0</TotalTimeSeconds>"), "time excludes the pause")
        expect(tcx.contains("<DistanceMeters>500.0</DistanceMeters>\n<Calories>12</Calories>"),
               "Health's distance and energy")
        expectEqual(count("<Track>", in: tcx), 2, "one track on each side of the pause")
        expectEqual(count("<Trackpoint>", in: tcx), 91, "every kept point")
        expect(tcx.contains(
            "<Trackpoint><Time>2026-12-11T14:40:01.000Z</Time><Position>"
                + "<LatitudeDegrees>1.3000100</LatitudeDegrees><LongitudeDegrees>103.8000000</LongitudeDegrees>"
                + "</Position><AltitudeMeters>10.0</AltitudeMeters><DistanceMeters>5.0</DistanceMeters>"
                + "<HeartRateBpm><Value>100</Value></HeartRateBpm></Trackpoint>"
        ), "one complete point")

        let appOnly = text(StravaRideFileWriter.document(for: ride, format: .tcx, creator: .appOnly))
        expect(appOnly.contains("<Name>Bicino</Name>"), "a ride without a Bicino names only the app")
        expect(!appOnly.contains("Bicino One"), "and never claims the device")

        var bare = ride
        bare.distanceMeters = nil
        bare.distances = []
        bare.activeDuration = 0
        bare.activeKilocalories = nil
        let fallback = text(StravaRideFileWriter.document(for: bare, format: .tcx, creator: .appOnly))
        expect(fallback.contains("<TotalTimeSeconds>90.0</TotalTimeSeconds>"), "time from start, end and pauses")
        expect(fallback.contains("<Calories>0</Calories>"), "unknown energy is zero")
        expect(!fallback.contains("<DistanceMeters>0.0</DistanceMeters>"), "distance falls back to the route length")
    }

    static func testGPXAndRidesWithoutARoute() {
        var ride = sampleRide()
        let gpx = text(StravaRideFileWriter.document(for: ride, format: .gpx, creator: .bicinoOne))
        expect(gpx.contains("<gpx version=\"1.1\" creator=\"Bicino One\" "), "GPX creator")
        expectEqual(count("<trkseg>", in: gpx), 2, "one segment on each side of the pause")
        expect(gpx.contains(
            "<trkpt lat=\"1.3000100\" lon=\"103.8000000\"><ele>10.0</ele>"
                + "<time>2026-12-11T14:40:01.000Z</time><extensions><gpxtpx:TrackPointExtension>"
                + "<gpxtpx:hr>100</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>"
        ), "one complete GPX point")

        ride.locations = []
        expect(StravaRideFileWriter.document(for: ride, format: .gpx, creator: .appOnly) == nil,
               "GPX cannot carry a ride without positions")
        let tcx = text(StravaRideFileWriter.document(for: ride, format: .tcx, creator: .appOnly))
        expect(!tcx.contains("<Position>"), "no invented positions")
        expectEqual(count("<Trackpoint>", in: tcx), 19, "heart-rate times outside the pause")
        ride.heartRates = []
        expect(StravaRideFileWriter.document(for: ride, format: .tcx, creator: .appOnly) == nil,
               "nothing to send without a single point")
    }

    static func testTimestampsAndNumbersIgnoreTheRegion() {
        typealias Writer = StravaRideFileWriter
        expectEqual(Writer.timestamp(Date(timeIntervalSince1970: 0)), "1970-01-01T00:00:00.000Z", "epoch")
        expectEqual(Writer.timestamp(Date(timeIntervalSince1970: 951_782_400.5)), "2000-02-29T00:00:00.500Z", "leap day")
        expectEqual(Writer.timestamp(Date(timeIntervalSince1970: 1_798_761_599.9996)), "2027-01-01T00:00:00.000Z",
                    "rounding carries into the next year")
        expectEqual(Writer.timestamp(Date(timeIntervalSince1970: -0.25)), "1969-12-31T23:59:59.750Z", "before 1970")
        var ride = sampleRide()
        ride.locations = [.init(time: at(1), latitude: -33.8567844, longitude: 151.2152967, altitudeMeters: -3.26)]
        let tcx = text(StravaRideFileWriter.document(for: ride, format: .tcx, creator: .appOnly))
        expect(tcx.contains("<LatitudeDegrees>-33.8567844</LatitudeDegrees>"), "a point as decimal separator")
        expect(tcx.contains("<AltitudeMeters>-3.3</AltitudeMeters>"), "altitude to a tenth")
    }

    static func testGzipRoundTrip() {
        let document = StravaRideFileWriter.document(for: sampleRide(), format: .tcx, creator: .bicinoOne)!
        guard let zipped = StravaRideFileWriter.gzip(document) else {
            expect(false, "gzip produced nothing")
            return
        }
        expectEqual(Array(zipped.prefix(3)), [0x1F, 0x8B, 0x08], "gzip header")
        expect(zipped.count < document.count / 5, "a ride file compresses well")
        let length = zipped.suffix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        expectEqual(Int(length), document.count, "gzip trailer holds the original length")
        expectEqual(StravaRideFileWriter.gzip(Data())?.prefix(2).map { $0 }, [0x1F, 0x8B], "empty input still yields a gzip file")
    }

    static func testLedgerOnlyTakesRidesAfterUploadWasTurnedOn() {
        var ledger = StravaRideUploadLedger()
        var settings = StravaRideUploadSettings()
        let before = StravaRideUploadCandidate(
            workoutID: UUID(), startDate: at(-7_200), endDate: at(-3_600), activeDuration: 3_000, distanceMeters: 20_000
        )
        let ride = StravaRideUploadCandidate(
            workoutID: UUID(), startDate: at(0), endDate: at(3_600), activeDuration: 3_000, distanceMeters: 20_000
        )
        let short = StravaRideUploadCandidate(
            workoutID: UUID(), startDate: at(4_000), endDate: at(4_100), activeDuration: 100, distanceMeters: 300
        )
        let brief = StravaRideUploadCandidate(
            workoutID: UUID(), startDate: at(4_200), endDate: at(4_260), activeDuration: 60, distanceMeters: nil
        )
        expect(!ledger.note([before, ride], settings: settings, now: at(5_000)), "nothing is taken while upload is off")
        settings.enabledSince = at(-60)
        settings.minimumDistanceMeters = 1_000
        settings.minimumDurationSeconds = 120
        expect(ledger.note([before, ride, short, brief], settings: settings, now: at(5_000)), "new rides are taken")
        expect(ledger[before.workoutID] == nil, "a ride from before upload was turned on is never sent")
        expectEqual(ledger[ride.workoutID]?.state, .pending, "a ride after it waits to be sent")
        expectEqual(ledger[short.workoutID]?.state, .skipped, "below the minimum distance")
        expectEqual(ledger[brief.workoutID]?.state, .skipped, "below the minimum time")
        expect(!ledger.note([ride, short], settings: settings, now: at(6_000)), "a known ride is not added twice")
        expectEqual(ledger.automaticWork(now: at(6_000)).map(\.workoutID), [ride.workoutID], "skipped rides are left alone")
        expect(ledger.requestByRider(short.workoutID, now: at(6_000)), "the rider may still send a skipped ride")
        expectEqual(ledger.automaticWork(now: at(6_000)).map(\.workoutID), [ride.workoutID, short.workoutID], "oldest first")

        let data = try! JSONEncoder().encode(ledger)
        expectEqual(try! JSONDecoder().decode(StravaRideUploadLedger.self, from: data), ledger, "survives being stored")
    }

    static func testLedgerNeverResendsARideWithoutAnAnswer() {
        var ledger = StravaRideUploadLedger()
        var settings = StravaRideUploadSettings()
        settings.enabledSince = at(-60)
        let id = UUID()
        ledger.note([.init(workoutID: id, startDate: at(0), endDate: at(600), activeDuration: 600, distanceMeters: 4_000)],
                    settings: settings, now: at(700))

        ledger.apply(.sendStarted(creator: .bicinoOne), to: id, now: at(700))
        expectEqual(ledger[id]?.state, .sending, "marked before the request leaves")
        expectEqual(ledger[id]?.creator, .bicinoOne, "remembers what Strava was told")
        expect(ledger.automaticWork(now: at(701)).isEmpty, "a ride on its way is not started again")
        ledger.apply(.sendStarted(creator: .appOnly), to: id, now: at(701))
        expectEqual(ledger[id]?.attempts, 1, "a second start while sending is ignored")

        // The app is stopped before Strava answers.
        expect(ledger.recoverInterruptedSends(now: at(800)), "found after a restart")
        expectEqual(ledger[id]?.state, .checkStrava, "may or may not be on Strava")
        expect(ledger.automaticWork(now: at(100_000)).isEmpty, "never sent again on its own")
        ledger.apply(.accepted(uploadID: 9), to: id, now: at(900))
        expectEqual(ledger[id]?.state, .checkStrava, "a stale answer changes nothing")

        // Only the rider can ask again; Strava then reports the ride it has.
        expect(ledger.requestByRider(id, now: at(1_000)), "the rider asks")
        ledger.apply(.sendStarted(creator: .bicinoOne), to: id, now: at(1_000))
        ledger.apply(.finished(activityID: 21_234_316), to: id, now: at(1_005))
        expectEqual(ledger[id]?.state, .done, "done")
        expectEqual(ledger[id]?.activityID, 21_234_316, "with Strava's activity")
        expectEqual(ledger[id]?.attempts, 2, "two attempts counted")
        expect(!ledger.requestByRider(id, now: at(1_100)), "a finished ride cannot be sent again")
        ledger.apply(.refused("late"), to: id, now: at(1_200))
        expectEqual(ledger[id]?.state, .done, "and stays finished")

        // The same when the request itself reports no answer.
        let other = UUID()
        ledger.note([.init(workoutID: other, startDate: at(2_000), endDate: at(2_600), activeDuration: 600, distanceMeters: 4_000)],
                    settings: settings, now: at(2_700))
        ledger.apply(.sendStarted(creator: .appOnly), to: other, now: at(2_700))
        ledger.apply(.noAnswer, to: other, now: at(2_760))
        expectEqual(ledger[other]?.state, .checkStrava, "a lost answer is not a failure to retry")
    }

    static func testLedgerRouteWaitAndPostponement() {
        var ledger = StravaRideUploadLedger()
        var settings = StravaRideUploadSettings()
        settings.enabledSince = at(-60)
        let id = UUID()
        ledger.note([.init(workoutID: id, startDate: at(0), endDate: at(600), activeDuration: 600, distanceMeters: 4_000)],
                    settings: settings, now: at(700))
        ledger.apply(.routeMissing, to: id, now: at(700))
        expectEqual(ledger[id]?.state, .waitingForRoute, "waits for Health to deliver the route")
        expect(ledger.automaticWork(now: at(800)).isEmpty, "not asked again at once")
        expectEqual(ledger.automaticWork(now: at(700 + 601)).count, 1, "asked again ten minutes later")
        expect(!ledger.shouldSendWithoutRoute(id, now: at(600 + 3_600)), "an hour is not long enough")
        expect(ledger.shouldSendWithoutRoute(id, now: at(600 + 6 * 3_600)), "after six hours it goes without a route")

        ledger.apply(.sendStarted(creator: .appOnly), to: id, now: at(2_000))
        ledger.apply(.postponed(until: at(2_900), detail: "Strava is busy."), to: id, now: at(2_001))
        expectEqual(ledger[id]?.state, .pending, "a request that never left may be repeated")
        expect(ledger.automaticWork(now: at(2_500)).isEmpty, "but not before the given time")
        expectEqual(ledger.automaticWork(now: at(2_901)).count, 1, "then again")

        ledger.apply(.sendStarted(creator: .appOnly), to: id, now: at(3_000))
        ledger.apply(.accepted(uploadID: 77), to: id, now: at(3_001))
        expectEqual(ledger[id]?.uploadID, 77, "Strava's upload number")
        expect(ledger.automaticWork(now: at(3_003)).isEmpty, "Strava gets a few seconds")
        expectEqual(ledger.automaticWork(now: at(3_007)).count, 1, "then is asked for the result")
        ledger.apply(.accepted(uploadID: 77), to: id, now: at(3_007))
        expect(ledger.automaticWork(now: at(3_030)).isEmpty, "and after that once a minute")
        ledger.apply(.refused("The file is empty."), to: id, now: at(3_100))
        expectEqual(ledger[id]?.state, .failed, "Strava refused it")
        expectEqual(ledger[id]?.detail, "The file is empty.", "with its reason")
        expect(ledger.automaticWork(now: at(900_000)).isEmpty, "a refused ride is not retried on its own")
    }

    static func testConnectionLogDecidesTheDeviceName() {
        var log = BicinoConnectionLog()
        expectEqual(log.creator(from: at(0), to: at(3_600)), .appOnly, "no Bicino seen")
        log.noteConnected(firmwareTarget: "WAVESHARE_AMOLED_175", at: at(100))
        expectEqual(log.creator(from: at(0), to: at(3_600)), .appOnly, "a single moment is not a ride with a Bicino")
        for second in stride(from: 160.0, through: 1_000, by: 60) {
            log.noteConnected(firmwareTarget: "WAVESHARE_AMOLED_175", at: at(second))
        }
        expectEqual(log.spans.count, 1, "regular sightings extend one connection")
        expectEqual(log.creator(from: at(0), to: at(3_600)), .bicinoOne, "connected during the ride")
        expectEqual(log.creator(from: at(990), to: at(3_600)), .appOnly, "connected only for its first seconds")
        expectEqual(log.creator(from: at(2_000), to: at(3_600)), .appOnly, "connected before the ride only")
        expectEqual(log.creator(from: at(-3_600), to: at(50)), .appOnly, "connected after the ride only")

        log.noteConnected(firmwareTarget: "WAVESHARE_AMOLED_175", at: at(5_000))
        expectEqual(log.spans.count, 2, "a long silence starts a new connection")
        expectEqual(log.creator(from: at(1_100), to: at(4_900)), .appOnly, "the silence in between does not count")

        var other = BicinoConnectionLog()
        for second in stride(from: 0.0, through: 600, by: 60) {
            other.noteConnected(firmwareTarget: "WAVESHARE_EPAPER_397", at: at(second))
        }
        expectEqual(other.creator(from: at(0), to: at(600)), .appOnly, "the e-paper board is not a Bicino One")
        expect(BicinoConnectionLog.isBicinoOne("WAVESHARE_AMOLED_206"), "the 2.06 board is")
        expect(BicinoConnectionLog.isBicinoOne("WAVESHARE_AMOLED_175_GNSS"), "and the 1.75 with GNSS")
        expect(!BicinoConnectionLog.isBicinoOne(""), "an unknown board is not")

        other.noteConnected(firmwareTarget: "WAVESHARE_AMOLED_206", at: at(15 * 24 * 3_600))
        expectEqual(other.spans.count, 1, "old connections are forgotten")
    }

    static func testUploadRequestAndBody() {
        let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!
        expectEqual(StravaRideUploadAPI.externalID(for: id), "bicino-0a1b2c3d-0000-4000-8000-00000000abcd",
                    "named after Health's workout")
        let request = StravaRideUploadAPI.uploadRequest(accessToken: "token", workoutID: id, format: .tcx, boundary: "b")
        expectEqual(request.url?.absoluteString, "https://www.strava.com/api/v3/uploads", "Strava's upload address")
        expectEqual(request.httpMethod, "POST", "POST")
        expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token", "the rider's token")
        expectEqual(request.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=b", "multipart")

        let body = StravaRideUploadAPI.uploadBody(
            compressedFile: Data([0x1F, 0x8B, 0xFF, 0x00]), workoutID: id, format: .tcx, boundary: "b"
        )
        let expected = "--b\r\nContent-Disposition: form-data; name=\"data_type\"\r\n\r\ntcx.gz\r\n"
            + "--b\r\nContent-Disposition: form-data; name=\"external_id\"\r\n\r\n"
            + "bicino-0a1b2c3d-0000-4000-8000-00000000abcd\r\n"
            + "--b\r\nContent-Disposition: form-data; name=\"sport_type\"\r\n\r\nRide\r\n"
            + "--b\r\nContent-Disposition: form-data; name=\"file\"; "
            + "filename=\"bicino-0a1b2c3d-0000-4000-8000-00000000abcd.tcx.gz\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n"
        expectEqual(Data(body.prefix(expected.utf8.count)), Data(expected.utf8), "fields, then the file")
        expectEqual(Array(body.suffix(13)), [0x1F, 0x8B, 0xFF, 0x00] + Array("\r\n--b--\r\n".utf8), "file bytes untouched")
        let bodyText = String(decoding: body, as: UTF8.self)
        for absent in ["name=\"name\"", "name=\"description\"", "name=\"trainer\"", "name=\"commute\""] {
            expect(!bodyText.contains(absent), "\(absent) is left to Strava")
        }
        expectEqual(StravaRideFileFormat.gpx.compressedDataType, "gpx.gz", "GPX data type")

        let status = StravaRideUploadAPI.statusRequest(accessToken: "token", uploadID: 42)
        expectEqual(status.url?.absoluteString, "https://www.strava.com/api/v3/uploads/42", "status address")
        expectEqual(status.httpMethod, "GET", "GET")
    }

    static func testOutcomes() {
        typealias API = StravaRideUploadAPI
        func outcome(_ status: Int, _ json: String, retryAfter: String? = nil) -> API.Outcome {
            API.outcome(status: status, retryAfter: retryAfter, body: Data(json.utf8))
        }
        expectEqual(
            outcome(201, #"{"id":16486788,"external_id":"x","error":null,"status":"Your activity is still being processed.","activity_id":null}"#),
            .processing(uploadID: 16_486_788), "accepted and processing"
        )
        expectEqual(
            outcome(200, #"{"id":16486788,"error":null,"status":"Your activity is ready.","activity_id":21299036787}"#),
            .finished(activityID: 21_299_036_787), "ready"
        )
        expectEqual(
            outcome(200, #"{"id":5,"error":"ride.tcx.gz duplicate of activity 21234316","status":"There was an error processing your activity.","activity_id":null}"#),
            .finished(activityID: 21_234_316), "a ride Strava already has is done, not failed"
        )
        expectEqual(
            outcome(200, #"{"id":5,"error":"ride.tcx.gz duplicate of <a href='/activities/21234316' target='_blank'>Evening Ride</a>","activity_id":null}"#),
            .finished(activityID: 21_234_316), "the same with a link"
        )
        expectEqual(
            outcome(200, #"{"id":5,"error":"duplicate of an earlier upload","activity_id":null}"#),
            .finished(activityID: nil), "a duplicate without a number is still on Strava"
        )
        expectEqual(
            outcome(200, #"{"id":5,"error":"The file is <b>empty</b>.","activity_id":null}"#),
            .refused("The file is empty."), "an error is shown as plain text"
        )
        expectEqual(outcome(400, #"{"message":"Bad Request","errors":[{"resource":"Upload","field":"file","code":"invalid"}]}"#),
                    .refused("Bad Request"), "a rejected request")
        expectEqual(outcome(400, "not json"), .refused("Strava did not accept the ride (400)."), "no message at all")
        expectEqual(outcome(401, #"{"message":"Authorization Error"}"#), .unauthorized, "token not accepted")
        expectEqual(outcome(403, "{}"), .unauthorized, "no permission to upload")
        expectEqual(outcome(429, "{}", retryAfter: "120"), .rateLimited(retryAfterSeconds: 120), "rate limit with a wait")
        expectEqual(outcome(429, "{}"), .rateLimited(retryAfterSeconds: nil), "rate limit without one")
        expectEqual(outcome(503, "<html>"), .unavailable, "Strava is down")
        expectEqual(outcome(201, "<html>"), .unavailable, "success without a readable answer is not a success")
        expectEqual(outcome(201, #"{"id":true,"activity_id":false}"#), .unavailable, "booleans are not numbers")
        expect(API.duplicateActivity(in: "unrelated") == nil, "not every error is a duplicate")
    }
}
