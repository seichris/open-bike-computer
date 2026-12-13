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
    private var _storeWorks = true
    private var _grants: [StravaGrantRequest] = []
    private var _reports: [StravaSendReport] = []
    var grants: [StravaGrantRequest] { locked { _grants } }
    var reports: [StravaSendReport] { locked { _reports } }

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
    var storeWorks: Bool {
        get { locked { _storeWorks } }
        set { locked { _storeWorks = newValue } }
    }
    var uploads: Int { requests.filter { $0.request.httpMethod == "POST" }.count }

    func answer(_ status: Int, _ json: String, retryAfter: String? = nil) {
        locked { _answers.append(.success(.init(status: status, retryAfter: retryAfter, body: Data(json.utf8)))) }
    }
    func fail(_ error: StravaRideUploadTransportError) { locked { _answers.append(.failure(error)) } }

    func environment(for workoutID: UUID) -> StravaRideUploadEnvironment {
        StravaRideUploadEnvironment(
            now: { self.now },
            ride: { id in
                var ride = try self.ride.get()
                ride.workoutID = id
                return ride
            },
            currentAuthorization: { "auth_" + String(repeating: "a", count: 32) },
            grant: { query in
                self.locked { self._grants.append(query) }
                return StravaSendGrant(
                    requestID: query.requestId, authorizationID: query.authorizationId,
                    sendID: "send_" + String(repeating: "z", count: 32),
                    externalID: StravaRideUploadAPI.externalID(for: query.workoutId),
                    credential: .init(accessToken: try self.token.get(), expiresAt: self.now.addingTimeInterval(3600))
                )
            },
            report: { report in self.locked { self._reports.append(report) } },
            accessToken: { try self.token.get() },
            send: { request, body in
                try self.locked {
                    self._requests.append((request, body, self._saved?[workoutID]?.state))
                    guard !self._answers.isEmpty else { throw StravaRideUploadTransportError.noAnswer }
                    return self._answers.removeFirst()
                }.get()
            },
            creator: { _, _ in self.creator },
            save: { ledger, previous in
                self.locked {
                    guard self._storeWorks else { return false }
                    if self._saved?.recordID == ledger.recordID, self._saved?.revision != previous {
                        return false
                    }
                    self._saved = ledger
                    return true
                }
            }
        )
    }
}

private nonisolated final class FollowedRedirect: @unchecked Sendable {
    private let lock = NSLock()
    private var _asked = false
    private var _request: URLRequest?
    func set(_ request: URLRequest?) {
        lock.lock()
        _asked = true
        _request = request
        lock.unlock()
    }
    var wasAsked: Bool { lock.lock(); defer { lock.unlock() }; return _asked }
    var request: URLRequest? { lock.lock(); defer { lock.unlock() }; return _request }
}

private func ledgerWithOneRide(_ id: UUID) -> StravaRideUploadLedger {
    ledgerWithRides([id])
}

private func ledgerWithRides(_ ids: [UUID]) -> StravaRideUploadLedger {
    var ledger = StravaRideUploadLedger()
    var settings = StravaRideUploadSettings()
    settings.enabledSince = at(-60)
    settings.authorizationID = "auth_" + String(repeating: "a", count: 32)
    ledger.note(ids.enumerated().map { offset, id in
        .init(workoutID: id, startDate: at(Double(offset)), endDate: at(120 + Double(offset)),
              activeDuration: 90, distanceMeters: 500)
    }, settings: settings, now: at(700))
    return ledger
}

/// Inflates a gzip file with the system's own tool.
private func gunzip(_ data: Data) -> Data? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
    process.arguments = ["-c"]
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    DispatchQueue.global().async {
        input.fileHandleForWriting.write(data)
        try? input.fileHandleForWriting.close()
    }
    let inflated = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return process.terminationStatus == 0 ? inflated : nil
}

@main
struct StravaRideUploadTests {
    static func testLinkedAccountPermissions() throws {
        var linked = StravaConnectionStatusV1(
            enabled: true, connected: true, grantedScopes: ["read"],
            canReadPrivateRoutes: false, connectedAt: rideStart,
            activityUploadAvailable: true, canUploadActivities: true
        )
        for flag in ["", #","signInConfirmed":false"#, #","signInConfirmed":true"#] {
            let payload = #"{"id":"account-A"\#(flag)}"#
            linked.authorization = try JSONDecoder().decode(StravaAuthorizationV1.self, from: Data(payload.utf8))
            expectEqual(linked.authorizationID, "account-A", "disconnect retains linked identity")
            expectEqual(linked.uploadAuthorizationID, flag.hasSuffix("true") ? "account-A" : nil,
                        "upload requires confirmed sign-in")
        }
        linked.canUploadActivities = false
        expectEqual(linked.authorizationID, "account-A", "disconnect remains available after revocation")
        expectEqual(linked.uploadAuthorizationID, nil, "revocation prevents new sends")
        expectEqual(StravaConnectionStatusV1.unavailable.authorizationID, nil, "no link when disconnected")
    }

    static func main() async {
        do { try testLinkedAccountPermissions() }
        catch { expect(false, "authorization decoding failed") }
        await testRunnerSendsOnceAndFollowsStravaToTheActivity()
        await testRunnerNeverRepeatsAnUnansweredUpload()
        await testGrantAndReportRecovery()
        await testTerminalUnknownSendUnblocksQueueWithoutRetryingUpload()
        await testStaleAndUnboundRecordsDoNotHaltAutomaticWork()
        await testLegacyUnboundAcceptedBecomesReconciliationOnly()
        await testValidGlobalBlockersRemainActiveWithStaleRecords()
        await testGrantPermissionFailureSeparatesFromTransientFailure()
        await testRunnerWaitsForHealthStravaPermissionAndTheRoute()
        await testRunnerSendsNothingWhenItsRecordCannotBeStored()
        await testRunnerStopsAskingAboutAFileStravaNeverFinishes()
        await testAFailedQuestionNeverSendsTheFileAgain()
        await testRunnerEndsThePassAndGivesUpInTime()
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
        testLedgerForgetsOldRidesForGood()
        testForgottenRidesStayForgottenThroughTheStore()
        testPausesFromWorkoutEvents()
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

    static func testGrantAndReportRecovery() async {
        let id = sampleRide().workoutID
        let world = UploadWorld()
        var ledger = ledgerWithOneRide(id)
        var env = world.environment(for: id)
        let original = env.grant
        world.token = .failure(.unavailable(retryAfterSeconds: nil))
        await StravaRideUploadRunner.advance(id, in: &ledger, environment: env)
        guard let saved = world.saved, let first = world.grants.first else {
            expect(false, "request must be durable before asking")
            return
        }
        expectEqual(first.requestId, saved[id]?.requestID, "grant identity saved before request")
        ledger = saved
        world.token = .success("token")
        env.grant = { query in
            let response = try await original(query)
            return StravaSendGrant(requestID: response.requestID, authorizationID: "another",
                                   sendID: response.sendID, externalID: response.externalID,
                                   credential: response.credential)
        }
        await StravaRideUploadRunner.advance(id, in: &ledger, environment: env)
        expectEqual(world.grants.last?.requestId, first.requestId, "lost grant reuses the same request")
        expectEqual(world.uploads, 0, "a grant for another athlete is unusable")
        env = world.environment(for: id)
        env.currentAuthorization = { world.grants.count < 3 ? first.authorizationId : "changed" }
        await StravaRideUploadRunner.advance(id, in: &ledger, environment: env)
        expectEqual(world.uploads, 0, "account swap after request blocks the file")
        let stale = ledger
        env = world.environment(for: id)
        env.report = { _ in throw StravaRideUploadTransportError.noAnswer }
        let canonical = StravaRideUploadAPI.externalID(for: UUID())
        env.grant = { query in
            let response = try await original(query)
            return StravaSendGrant(requestID: response.requestID, authorizationID: response.authorizationID,
                                   sendID: response.sendID, externalID: canonical, credential: response.credential)
        }
        world.answer(201, #"{"activity_id":88}"#)
        await StravaRideUploadRunner.advance(id, in: &ledger, environment: env)
        expectEqual(world.saved?[id]?.pendingReport?.activityId, "88", "undelivered evidence persisted")
        expect(world.requests.first?.body?.range(of: Data(canonical.utf8)) != nil, "canonical external ID used")
        var crossed = stale
        await StravaRideUploadRunner.advance(id, in: &crossed, environment: env)
        expectEqual(world.uploads, 1, "a stale copy cannot send again")
        ledger = world.saved ?? ledger
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: world.environment(for: id))
        expectEqual(world.reports.last?.outcome, "onStrava", "retry reports after restart")
        expectEqual(world.uploads, 1, "no second file")
        expect(ledger[id]?.pendingReport == nil, "acknowledgement stored")
        var crashed = ledgerWithOneRide(id)
        let recovery = UploadWorld()
        crashed.apply(.sendStarted(creator: .appOnly), to: id, now: world.now)
        crashed.records[0].pendingReport = StravaSendReport(
            sendId: "send_" + String(repeating: "a", count: 32), recordId: first.recordId, outcome: "unclear"
        )
        await StravaRideUploadRunner.runAutomaticWork(on: &crashed, environment: recovery.environment(for: id))
        expect(recovery.reports.isEmpty, "a second worker cannot report over the live sender")
        crashed.recoverInterruptedSends(now: world.now)
        await StravaRideUploadRunner.runAutomaticWork(on: &crashed, environment: recovery.environment(for: id))
        expectEqual(recovery.reports.last?.outcome, "unclear", "relaunch preserves uncertainty")
        expectEqual(recovery.uploads, 0, "an interrupted send cannot post on relaunch")
        var unbound = ledgerWithOneRide(id)
        unbound.records[0].authorizationID = nil
        await StravaRideUploadRunner.advance(id, in: &unbound, environment: env)
        expectEqual(world.uploads, 1, "unbound old record needs a choice")
        expect(unbound.chooseAccount(first.authorizationId, for: id, now: world.now), "bind explicit choice")
        expectEqual(unbound[id]?.authorizationID, first.authorizationId, "bind exact destination")
    }

    static func testTerminalUnknownSendUnblocksQueueWithoutRetryingUpload() async {
        let authA = "auth_" + String(repeating: "a", count: 32)
        let authB = "auth_" + String(repeating: "b", count: 32)
        let recordID = UUID()

        // 1. A completed ride from disconnected Account A whose report returns
        // explicit terminal unknownSend clears pendingReport/requestID while
        // preserving earlierSendStarted and authorizationID, unblocking Account B.
        do {
            let rideA = UUID()
            let rideB = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            ledger.recordID = recordID
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = authA
            ledger.note([
                .init(workoutID: rideA, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: rideA, now: at(700))
            ledger.apply(.finished(activityID: 42), to: rideA, now: at(701))
            let sendA = "send_" + String(repeating: "a", count: 32)
            ledger.records[0].requestID = UUID()
            ledger.records[0].pendingReport = StravaSendReport(
                sendId: sendA, recordId: recordID.uuidString.lowercased(), outcome: "onStrava", activityId: "42"
            )
            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: rideB, startDate: at(200), endDate: at(320), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(710))

            var env = world.environment(for: rideB)
            let baseReport = env.report
            env.currentAuthorization = { authB }
            env.report = { report in
                if report.sendId == sendA { throw StravaSendReportError.unknownSend }
                try await baseReport(report)
            }
            world.answer(201, #"{"id":99,"activity_id":100}"#)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "terminal unknownSend unblocks subsequent rides")
            expect(ledger[rideA]?.pendingReport == nil, "unreportable receipt cleared")
            expect(ledger[rideA]?.requestID == nil, "stale grant request cleared")
            expectEqual(ledger[rideA]?.earlierSendStarted, true, "durable send evidence preserved")
            expectEqual(ledger[rideA]?.authorizationID, authA, "authorization is never transferred")
            expectEqual(ledger[rideA]?.state, .done, "completed state preserved")
            expectEqual(ledger[rideB]?.state, .done, "new account ride uploads")
            expectEqual(world.uploads, 1, "only ride B was uploaded")
            expectEqual(world.grants.map(\.workoutId), [rideB], "ride A never requested a new grant")
        }

        // 2. Even for a "neverStarted" pending report or an .accepted ride,
        // terminal unknownSend never clears earlierSendStarted, moves active
        // states to .checkStrava so no upload is retried, and unblocks ride B.
        for (label, initialState, outcome) in [
            ("pending neverStarted", StravaRideUploadState.pending, "neverStarted"),
            ("accepted beingConfirmed", StravaRideUploadState.accepted, "beingConfirmed"),
        ] {
            let rideA = UUID()
            let rideB = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            ledger.recordID = recordID
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = authA
            ledger.note([
                .init(workoutID: rideA, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: rideA, now: at(700))
            if initialState == .pending {
                ledger.apply(.notSent(until: at(650), detail: nil), to: rideA, now: at(701))
            } else {
                ledger.apply(.accepted(uploadID: 777), to: rideA, now: at(701))
                ledger.records[0].notBefore = at(650)
            }
            let sendA = "send_" + String(repeating: "c", count: 32)
            ledger.records[0].requestID = UUID()
            ledger.records[0].pendingReport = StravaSendReport(
                sendId: sendA, recordId: recordID.uuidString.lowercased(), outcome: outcome
            )
            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: rideB, startDate: at(200), endDate: at(320), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(710))

            var env = world.environment(for: rideB)
            let baseReport = env.report
            env.currentAuthorization = { authB }
            env.report = { report in
                if report.sendId == sendA { throw StravaSendReportError.unknownSend }
                try await baseReport(report)
            }
            world.answer(201, #"{"id":101,"activity_id":102}"#)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "\(label): unblocks queue")
            expect(ledger[rideA]?.pendingReport == nil, "\(label): pendingReport cleared")
            expect(ledger[rideA]?.requestID == nil, "\(label): requestID cleared")
            expectEqual(ledger[rideA]?.earlierSendStarted, true, "\(label): earlierSendStarted stays true")
            expectEqual(ledger[rideA]?.authorizationID, authA, "\(label): original authorization kept")
            expectEqual(ledger[rideA]?.state, .checkStrava, "\(label): isolated to checkStrava without retrying")
            expect(ledger[rideA]?.uploadID == nil, "\(label): foreign uploadID cleared")
            expectEqual(ledger[rideB]?.state, .done, "\(label): ride B succeeds")
            expectEqual(world.uploads, 1, "\(label): ride A is never re-uploaded")
        }

        // 3. Ambiguous/transient report failure keeps pendingReport intact,
        // returns .waiting, and never retries the upload.
        do {
            let rideA = UUID()
            let rideB = UUID()
            let world = UploadWorld()
            var ledger = ledgerWithRides([rideA, rideB])
            ledger.recordID = recordID
            ledger.apply(.sendStarted(creator: .bicinoOne), to: rideA, now: at(700))
            ledger.apply(.noAnswer, to: rideA, now: at(701))
            let reqA = UUID()
            let reportA = StravaSendReport(
                sendId: "send_" + String(repeating: "d", count: 32),
                recordId: recordID.uuidString.lowercased(),
                outcome: "unclear"
            )
            ledger.records[0].requestID = reqA
            ledger.records[0].pendingReport = reportA

            var env = world.environment(for: rideB)
            env.report = { _ in throw StravaRideUploadTransportError.noAnswer }

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expectEqual(blocker, .waiting, "ambiguous report failure waits")
            expectEqual(ledger[rideA]?.pendingReport, reportA, "ambiguous report stays pending")
            expectEqual(ledger[rideA]?.requestID, reqA, "requestID stays intact on ambiguous report")
            expectEqual(ledger[rideA]?.earlierSendStarted, true, "send evidence stays intact")
            expectEqual(world.uploads, 0, "no upload is retried")
        }

        // 4. Storage failure when clearing terminal unknownSend fails closed.
        do {
            let rideA = UUID()
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(rideA)
            ledger.recordID = recordID
            ledger.apply(.sendStarted(creator: .bicinoOne), to: rideA, now: at(700))
            ledger.apply(.noAnswer, to: rideA, now: at(701))
            let reportA = StravaSendReport(
                sendId: "send_" + String(repeating: "e", count: 32),
                recordId: recordID.uuidString.lowercased(),
                outcome: "unclear"
            )
            ledger.records[0].pendingReport = reportA
            world.storeWorks = false
            var env = world.environment(for: rideA)
            env.report = { _ in throw StravaSendReportError.unknownSend }

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expectEqual(blocker, .storage, "unpersisted cleanup reports storage failure")
            expectEqual(ledger[rideA]?.pendingReport, reportA, "in-memory state reverts when save fails")
        }
    }

    static func testStaleAndUnboundRecordsDoNotHaltAutomaticWork() async {
        let authA = "auth_" + String(repeating: "a", count: 32)
        let authB = "auth_" + String(repeating: "b", count: 32)

        // 1. Legacy unbound .pending and .waitingForRoute records ahead of a
        // valid bound ride are skipped without rebinding or uploading.
        for (label, initialWaitingForRoute) in [
            ("unbound pending", false),
            ("unbound waitingForRoute", true),
        ] {
            let oldRide = UUID()
            let validRide = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = nil
            ledger.note([
                .init(workoutID: oldRide, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(500))
            if initialWaitingForRoute {
                ledger.apply(.routeMissing, to: oldRide, now: at(500))
                ledger.records[0].notBefore = at(650)
            }
            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: validRide, startDate: at(200), endDate: at(320), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))

            var env = world.environment(for: validRide)
            env.currentAuthorization = { authB }
            world.answer(201, #"{"id":201,"activity_id":202}"#)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "\(label): does not halt automatic work")
            expectEqual(
                ledger[oldRide]?.state,
                initialWaitingForRoute ? .waitingForRoute : .pending,
                "\(label): old ride state untouched"
            )
            expectEqual(ledger[oldRide]?.authorizationID, nil, "\(label): never automatically rebound")
            expectEqual(ledger[validRide]?.state, .done, "\(label): valid newer ride uploads")
            expectEqual(ledger[validRide]?.activityID, 202, "\(label): valid activity recorded")
            expectEqual(world.uploads, 1, "\(label): only the valid ride was uploaded")
            expectEqual(world.grants.map(\.workoutId), [validRide], "\(label): no grant requested for unbound ride")

            // Direct advance on the unbound record still reports permissionNeeded without uploading.
            let direct = await StravaRideUploadRunner.advance(oldRide, in: &ledger, environment: env)
            expectEqual(direct, .permissionNeeded, "\(label): direct advance reports mismatch")
            expectEqual(world.uploads, 1, "\(label): direct advance sends nothing")

            // Explicit rider account choice still works for unbound pending/waitingForRoute records.
            expect(ledger.chooseAccount(authB, for: oldRide, now: world.now), "\(label): rider can explicitly bind")
            expectEqual(ledger[oldRide]?.authorizationID, authB, "\(label): bound only after explicit choice")
        }

        // 2. Stale-bound .pending and .accepted records from Account A ahead of
        // a valid Account B ride are isolated: no upload, no polling, no rebinding.
        do {
            let stalePending = UUID()
            let staleAccepted = UUID()
            let validRide = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = authA
            ledger.note([
                .init(workoutID: stalePending, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
                .init(workoutID: staleAccepted, startDate: at(150), endDate: at(270), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(500))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: staleAccepted, now: at(500))
            ledger.apply(.accepted(uploadID: 555), to: staleAccepted, now: at(501))
            ledger.records[1].notBefore = at(650)

            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: validRide, startDate: at(300), endDate: at(420), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))

            var env = world.environment(for: validRide)
            env.currentAuthorization = { authB }
            world.answer(201, #"{"id":301,"activity_id":302}"#)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "stale Account A rides do not block Account B")
            expectEqual(ledger[stalePending]?.state, .pending, "stale pending stays pending")
            expectEqual(ledger[stalePending]?.authorizationID, authA, "stale pending keeps Account A binding")
            expectEqual(ledger[staleAccepted]?.state, .accepted, "stale accepted stays accepted for Account A")
            expectEqual(ledger[staleAccepted]?.authorizationID, authA, "stale accepted keeps Account A binding")
            expectEqual(ledger[staleAccepted]?.uploadID, 555, "stale accepted keeps uploadID for Account A")
            expectEqual(ledger[validRide]?.state, .done, "Account B ride uploads and completes")
            expectEqual(world.uploads, 1, "only Account B ride uploaded")
            expectEqual(world.requests.count, 1, "Account A accepted upload was never polled under Account B")
            expectEqual(world.grants.map(\.workoutId), [validRide], "only Account B requested a grant")

            // If Account A is connected again later, its accepted upload can still be polled under Account A.
            var envA = world.environment(for: staleAccepted)
            envA.currentAuthorization = { authA }
            world.answer(200, #"{"id":555,"activity_id":556}"#)
            let blockerA = await StravaRideUploadRunner.advance(staleAccepted, in: &ledger, environment: envA)
            expect(blockerA == nil, "Account A can poll its own accepted upload")
            expectEqual(ledger[staleAccepted]?.state, .done, "Account A upload finishes under Account A")
            expectEqual(ledger[staleAccepted]?.activityID, 556, "Account A activity recorded")
        }

        // 3. Stale-bound records with pending reports flush their reports (200 OK)
        // and then stay isolated without blocking or uploading/polling under Account B.
        for (label, initialState, outcome) in [
            ("stale pending report ok", StravaRideUploadState.pending, "neverStarted"),
            ("stale accepted report ok", StravaRideUploadState.accepted, "beingConfirmed"),
        ] {
            let rideA = UUID()
            let rideB = UUID()
            let recordID = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            ledger.recordID = recordID
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = authA
            ledger.note([
                .init(workoutID: rideA, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(500))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: rideA, now: at(500))
            if initialState == .pending {
                ledger.apply(.notSent(until: at(650), detail: nil), to: rideA, now: at(501))
            } else {
                ledger.apply(.accepted(uploadID: 888), to: rideA, now: at(501))
                ledger.records[0].notBefore = at(650)
            }
            let sendA = "send_" + String(repeating: "f", count: 32)
            ledger.records[0].requestID = UUID()
            ledger.records[0].pendingReport = StravaSendReport(
                sendId: sendA, recordId: recordID.uuidString.lowercased(), outcome: outcome
            )
            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: rideB, startDate: at(200), endDate: at(320), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))

            var env = world.environment(for: rideB)
            env.currentAuthorization = { authB }
            world.answer(201, #"{"id":401,"activity_id":402}"#)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "\(label): unblocks Account B after flushing report")
            expect(ledger[rideA]?.pendingReport == nil, "\(label): pendingReport delivered and cleared")
            expectEqual(ledger[rideA]?.authorizationID, authA, "\(label): never rebound to Account B")
            expectEqual(ledger[rideA]?.state, initialState, "\(label): stale ride stays isolated")
            expectEqual(ledger[rideB]?.state, .done, "\(label): Account B ride succeeds")
            expectEqual(world.uploads, 1, "\(label): only Account B ride uploaded")
            expectEqual(world.requests.count, 1, "\(label): stale accepted upload never polled under Account B")
            expectEqual(world.grants.map(\.workoutId), [rideB], "\(label): only Account B got a grant")
            expect(world.reports.contains(where: { $0.sendId == sendA }), "\(label): original report was delivered")
        }
    }

    static func testLegacyUnboundAcceptedBecomesReconciliationOnly() async {
        let authB = "auth_" + String(repeating: "b", count: 32)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("strava-ride-upload-reconcile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 1. Legacy unbound .accepted ahead of a valid bound ride (both due and future notBefore)
        // settles to explicit reconciliation-only without polling or resending, even on manual retry.
        for (label, futureNotBefore) in [
            ("due legacy accepted", false),
            ("future-notBefore legacy accepted", true),
        ] {
            let legacyID = UUID()
            let validID = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = nil
            ledger.note([
                .init(workoutID: legacyID, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(500))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: legacyID, now: at(500))
            ledger.apply(.accepted(uploadID: 777), to: legacyID, now: at(501))
            // Simulate a pre-update legacy record that never stored earlierSendStarted or authorizationID.
            ledger.records[0].earlierSendStarted = nil
            ledger.records[0].authorizationID = nil
            ledger.records[0].notBefore = futureNotBefore ? at(9_000) : at(650)

            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: validID, startDate: at(200), endDate: at(320), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))

            var env = world.environment(for: validID)
            env.currentAuthorization = { authB }
            world.answer(201, #"{"id":501,"activity_id":502}"#)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "\(label): settles legacy accepted and continues")
            expectEqual(ledger[legacyID]?.state, .checkStrava, "\(label): moved to checkStrava")
            expectEqual(ledger[legacyID]?.reconciliationOnly, true, "\(label): marked explicit reconciliation-only")
            expectEqual(ledger[legacyID]?.earlierSendStarted, true, "\(label): send evidence recorded")
            expectEqual(ledger[legacyID]?.authorizationID, nil, "\(label): never rebound")
            expectEqual(ledger[legacyID]?.uploadID, nil, "\(label): foreign/unknown uploadID cleared")
            expectEqual(ledger[legacyID]?.notBefore, nil, "\(label): notBefore cleared")
            expect(ledger[legacyID]?.detail?.isEmpty == false, "\(label): explains reconciliation-only state")
            expectEqual(ledger[validID]?.state, .done, "\(label): valid newer ride uploads")
            expectEqual(world.uploads, 1, "\(label): only the valid ride was uploaded")
            expectEqual(world.requests.count, 1, "\(label): legacy uploadID was never polled")
            expectEqual(world.grants.map(\.workoutId), [validID], "\(label): no grant for legacy ride")

            // Manual retry and account rebinding must both be refused so no unsafe resend can happen.
            expect(!ledger.requestByRider(legacyID, now: world.now), "\(label): manual retry refused")
            expect(!ledger.chooseAccount(authB, for: legacyID, now: world.now), "\(label): account rebind refused")
            expectEqual(ledger[legacyID]?.state, .checkStrava, "\(label): remains checkStrava after manual retry")
            expectEqual(ledger[legacyID]?.reconciliationOnly, true, "\(label): remains reconciliation-only")
            expectEqual(ledger[legacyID]?.authorizationID, nil, "\(label): remains unbound")

            // Subsequent runs and direct advance never poll or resend it.
            let again = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            let direct = await StravaRideUploadRunner.advance(legacyID, in: &ledger, environment: env)
            expect(again == nil && direct == nil, "\(label): stays settled without blocking")
            expectEqual(world.requests.count, 1, "\(label): no further network traffic")

            // Persisted state round-trips reconciliationOnly cleanly.
            var stored = StravaRideUploadStoredState()
            stored.ledger = ledger
            let store = StravaRideUploadStore(fileURL: directory.appendingPathComponent("\(label).json"))
            do {
                try store.save(stored)
                let reloaded = try store.load()
                expectEqual(reloaded.ledger[legacyID]?.reconciliationOnly, true, "\(label): persisted reconciliationOnly")
                expectEqual(reloaded.ledger[legacyID]?.state, .checkStrava, "\(label): persisted state")
            } catch {
                expect(false, "\(label): store round-trip failed: \(error)")
            }
        }

        // 2. Unbound .accepted with a pending report settles to reconciliation-only
        // both on 200 OK and on terminal unknownSend.
        for (label, throwUnknownSend) in [
            ("unbound accepted pendingReport ok", false),
            ("unbound accepted pendingReport unknownSend", true),
        ] {
            let legacyID = UUID()
            let validID = UUID()
            let recordID = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            ledger.recordID = recordID
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = nil
            ledger.note([
                .init(workoutID: legacyID, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(500))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: legacyID, now: at(500))
            ledger.apply(.accepted(uploadID: 999), to: legacyID, now: at(501))
            let sendLegacy = "send_" + String(repeating: "g", count: 32)
            ledger.records[0].pendingReport = StravaSendReport(
                sendId: sendLegacy, recordId: recordID.uuidString.lowercased(), outcome: "beingConfirmed", uploadId: "999"
            )
            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: validID, startDate: at(200), endDate: at(320), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))

            var env = world.environment(for: validID)
            let baseReport = env.report
            env.currentAuthorization = { authB }
            env.report = { report in
                if throwUnknownSend && report.sendId == sendLegacy { throw StravaSendReportError.unknownSend }
                try await baseReport(report)
            }
            world.answer(201, #"{"id":601,"activity_id":602}"#)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "\(label): unblocks queue")
            expect(ledger[legacyID]?.pendingReport == nil, "\(label): clears pendingReport")
            expectEqual(ledger[legacyID]?.state, .checkStrava, "\(label): settled to checkStrava")
            expectEqual(ledger[legacyID]?.reconciliationOnly, true, "\(label): marked reconciliation-only")
            expectEqual(ledger[legacyID]?.uploadID, nil, "\(label): uploadID cleared")
            expect(!ledger.requestByRider(legacyID, now: world.now), "\(label): manual retry refused")
            expectEqual(ledger[validID]?.state, .done, "\(label): valid ride succeeds")
            expectEqual(world.uploads, 1, "\(label): only valid ride uploaded")
        }

        // 3. Storage failure while settling legacy unbound .accepted fails closed with .storage.
        do {
            let legacyID = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = nil
            ledger.note([
                .init(workoutID: legacyID, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(500))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: legacyID, now: at(500))
            ledger.apply(.accepted(uploadID: 777), to: legacyID, now: at(501))
            world.storeWorks = false
            var env = world.environment(for: legacyID)
            env.currentAuthorization = { authB }

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expectEqual(blocker, .storage, "unpersisted settlement reports storage failure")
            expectEqual(ledger[legacyID]?.state, .accepted, "in-memory state reverts when save fails")
            expectEqual(ledger[legacyID]?.reconciliationOnly, nil, "flag reverts when save fails")
        }
    }

    static func testValidGlobalBlockersRemainActiveWithStaleRecords() async {
        let authA = "auth_" + String(repeating: "a", count: 32)
        let authB = "auth_" + String(repeating: "b", count: 32)

        // 1. Missing current authorization (nil) remains a global .permissionNeeded blocker.
        do {
            let rideA = UUID()
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(rideA)
            var env = world.environment(for: rideA)
            env.currentAuthorization = { nil }
            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expectEqual(blocker, .permissionNeeded, "nil currentAuthorization is a global permissionNeeded blocker")
            expectEqual(world.uploads, 0, "nothing sent without an active authorization")
        }

        // 2. When a stale ride precedes two valid Account B rides, a global blocker
        // on the first valid ride still halts the pass before the second valid ride.
        for (label, expectedBlocker, configure) in [
            (
                "grant permissionNeeded",
                StravaRideUploadBlocker.permissionNeeded,
                { (_: UploadWorld, env: inout StravaRideUploadEnvironment) in
                    env.grant = { _ in throw StravaRideUploadTokenError.permissionNeeded }
                }
            ),
            (
                "phoneLocked",
                StravaRideUploadBlocker.phoneLocked,
                { (world: UploadWorld, _: inout StravaRideUploadEnvironment) in
                    world.ride = .failure(.phoneLocked)
                }
            ),
            (
                "Strava 429 waiting",
                StravaRideUploadBlocker.waiting,
                { (world: UploadWorld, _: inout StravaRideUploadEnvironment) in
                    world.answer(429, "{}")
                }
            ),
            (
                "Strava 401 permissionNeeded",
                StravaRideUploadBlocker.permissionNeeded,
                { (world: UploadWorld, _: inout StravaRideUploadEnvironment) in
                    world.answer(401, #"{"message":"Authorization Error"}"#)
                }
            ),
        ] as [(String, StravaRideUploadBlocker, (UploadWorld, inout StravaRideUploadEnvironment) -> Void)] {
            let staleID = UUID()
            let valid1 = UUID()
            let valid2 = UUID()
            let world = UploadWorld()
            var ledger = StravaRideUploadLedger()
            var settings = StravaRideUploadSettings()
            settings.enabledSince = at(-60)
            settings.authorizationID = authA
            ledger.note([
                .init(workoutID: staleID, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(500))
            settings.authorizationID = authB
            ledger.note([
                .init(workoutID: valid1, startDate: at(200), endDate: at(320), activeDuration: 90, distanceMeters: 500),
                .init(workoutID: valid2, startDate: at(400), endDate: at(520), activeDuration: 90, distanceMeters: 500),
            ], settings: settings, now: at(700))

            var env = world.environment(for: valid1)
            env.currentAuthorization = { authB }
            configure(world, &env)

            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expectEqual(blocker, expectedBlocker, "\(label): global blocker preserved")
            expectEqual(ledger[staleID]?.authorizationID, authA, "\(label): stale record untouched")
            expectEqual(ledger[valid2]?.state, .pending, "\(label): second valid ride waits behind global blocker")
            expect(world.grants.allSatisfy { $0.workoutId == valid1 }, "\(label): stopped before second valid ride")
        }
    }

    static func testGrantPermissionFailureSeparatesFromTransientFailure() async {
        let id = sampleRide().workoutID

        // Permission failure returns .permissionNeeded without postponing.
        do {
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(id)
            var env = world.environment(for: id)
            env.grant = { _ in throw StravaRideUploadTokenError.permissionNeeded }
            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expectEqual(blocker, .permissionNeeded, "permission failure surfaces as permissionNeeded")
            expect(ledger[id]?.notBefore == nil, "permission failure does not postpone as transient")
            expectEqual(world.uploads, 0, "nothing sent")
        }

        // Transient failure with Retry-After returns .waiting and postpones by Retry-After.
        do {
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(id)
            var env = world.environment(for: id)
            env.grant = { _ in throw StravaRideUploadTokenError.unavailable(retryAfterSeconds: 180) }
            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expectEqual(blocker, .waiting, "transient grant error waits")
            expectEqual(ledger[id]?.notBefore, world.now.addingTimeInterval(180), "respects Retry-After")
            expectEqual(world.uploads, 0, "nothing sent")
        }

        // Grant refusal alreadyOnStrava settles the ride without uploading.
        do {
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(id)
            var env = world.environment(for: id)
            env.grant = { _ in throw StravaGrantRefusal(answer: "alreadyOnStrava") }
            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
            expect(blocker == nil, "alreadyOnStrava settles without blocking")
            expectEqual(ledger[id]?.state, .done, "marked done")
            expectEqual(world.uploads, 0, "nothing sent")
        }
    }

    static func testRunnerNeverRepeatsAnUnansweredUpload() async {
        let id = sampleRide().workoutID
        for (label, script) in [
            ("no answer", { (world: UploadWorld) in world.fail(.noAnswer) }),
            ("service unavailable", { (world: UploadWorld) in world.answer(503, "{}") }),
            ("a gateway error", { (world: UploadWorld) in world.answer(502, "<html>") }),
            ("Strava's own error", { (world: UploadWorld) in world.answer(500, "{}") }),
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
            expectEqual(ledger[id]?.state, .checkStrava, "\(label): a duplicate needs verification")
            expectEqual(fresh.reports.last?.activityId, "21234316", "\(label): report the candidate")
        }

        // Requests that provably created nothing are repeated later, unasked.
        for (label, script, wait) in [
            ("not sent", { (world: UploadWorld) in world.fail(.notSent) }, 600.0),
            ("rate limited", { (world: UploadWorld) in world.answer(429, "{}", retryAfter: "120") }, 120.0),
        ] as [(String, (UploadWorld) -> Void, TimeInterval)] {
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(id)
            let environment = world.environment(for: id)
            script(world)
            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            expectEqual(blocker, .waiting, "\(label): the pass ends")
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

    static func testRunnerSendsNothingWhenItsRecordCannotBeStored() async {
        // If "sending" is not on disk and the app stops, the ride would look
        // unsent afterwards and go out a second time.
        let id = sampleRide().workoutID
        let world = UploadWorld()
        var ledger = ledgerWithOneRide(id)
        let environment = world.environment(for: id)
        world.storeWorks = false
        world.answer(201, #"{"id":3,"activity_id":4}"#)
        let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(blocker, .storage, "the screen is told why")
        expect(world.requests.isEmpty, "no file leaves without its mark on disk")
        expectEqual(ledger[id]?.state, .pending, "the ride waits")
        expectEqual(ledger[id]?.attempts, 0, "and no attempt is counted")
        expect(ledger[id]?.detail?.isEmpty == false, "with a reason")

        world.storeWorks = true
        world.now = at(700 + StravaRideUploadRunner.networkRetrySeconds + 1)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(ledger[id]?.state, .done, "sent once the record can be stored")
        expectEqual(world.uploads, 1, "exactly once")
    }

    static func testRunnerStopsAskingAboutAFileStravaNeverFinishes() async {
        let id = sampleRide().workoutID
        let world = UploadWorld()
        var ledger = ledgerWithOneRide(id)
        let environment = world.environment(for: id)
        let busy = #"{"id":16486788,"error":null,"status":"Your activity is still being processed.","activity_id":null}"#
        world.answer(201, busy)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        let acceptedAt = world.now

        var questions = 0
        while ledger[id]?.state == .accepted, questions < 1_000 {
            world.now = (ledger[id]?.notBefore ?? world.now).addingTimeInterval(1)
            world.answer(200, busy)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            questions += 1
        }
        expectEqual(ledger[id]?.state, .checkStrava, "the rider is told to look")
        expect(ledger[id]?.detail?.contains("Check Strava") == true, "in words")
        expect(questions < 40, "after a bounded number of questions (\(questions))")
        let waited = world.now.timeIntervalSince(acceptedAt)
        expect(waited >= StravaRideUploadLedger.processingPatienceSeconds
            && waited < StravaRideUploadLedger.processingPatienceSeconds + 1_800, "about six hours later")
        let asked = world.requests.count
        world.now = world.now.addingTimeInterval(10 * 86_400)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        await StravaRideUploadRunner.advance(id, in: &ledger, environment: environment)
        expectEqual(world.requests.count, asked, "and Strava is not asked again")
        expectEqual(world.uploads, 1, "the file went once")
        expect(ledger.requestByRider(id, now: world.now), "the rider can decide to send it again")
    }

    static func testAFailedQuestionNeverSendsTheFileAgain() async {
        let id = sampleRide().workoutID
        let busy = #"{"id":7,"activity_id":null}"#
        let failures: [(String, (UploadWorld) -> Void)] = [
            ("no answer", { $0.fail(.noAnswer) }),
            ("no network", { $0.fail(.notSent) }),
            ("Strava failing", { $0.answer(500, "{}") }),
            ("a plain limit", { $0.answer(429, "{}") }),
            ("an endless wait", { $0.answer(429, "{}", retryAfter: "inf") }),
            ("a huge wait", { $0.answer(429, "{}", retryAfter: "1e999") }),
            ("no number", { $0.answer(429, "{}", retryAfter: "nan") }),
            ("a negative wait", { $0.answer(429, "{}", retryAfter: "-5") }),
            ("another notation", { $0.answer(429, "{}", retryAfter: "0x10") }),
            ("a very long wait", { $0.answer(429, "{}", retryAfter: "999999") }),
            ("a very short wait", { $0.answer(429, "{}", retryAfter: "1") }),
        ]
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("strava-ride-upload-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (label, script) in failures {
            let world = UploadWorld()
            var ledger = ledgerWithOneRide(id)
            let environment = world.environment(for: id)
            world.answer(201, busy)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            world.now = at(710)
            script(world)
            let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            expectEqual(blocker, .waiting, "\(label): the pass ends")
            expectEqual(ledger[id]?.state, .accepted, "\(label): Strava still has the file")
            let wait = ledger[id]?.notBefore?.timeIntervalSince(world.now) ?? -1
            expect(wait >= 60 && wait <= 86_400, "\(label): asked again within a day, not at once (\(wait))")
            var state = StravaRideUploadStoredState()
            state.ledger = ledger
            let store = StravaRideUploadStore(fileURL: directory.appendingPathComponent("state.json"))
            expect((try? store.save(state)) != nil, "\(label): the record can still be stored")

            world.now = world.now.addingTimeInterval(wait + 1)
            world.answer(200, #"{"id":7,"activity_id":8}"#)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
            expectEqual(ledger[id]?.state, .done, "\(label): then answered")
            expectEqual(world.uploads, 1, "\(label): the file went once")
        }

        // Strava can still refuse a file while processing it.
        let world = UploadWorld()
        var ledger = ledgerWithOneRide(id)
        let environment = world.environment(for: id)
        world.answer(201, busy)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        world.now = at(710)
        world.answer(200, #"{"id":7,"error":"There was an error processing your activity.","activity_id":null}"#)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: environment)
        expectEqual(ledger[id]?.state, .checkStrava, "unknown wording cannot authorize another file")

        typealias Runner = StravaRideUploadRunner
        expectEqual(Runner.wait(nil, otherwise: 600), 600, "no wait given")
        expectEqual(Runner.wait(.infinity, otherwise: 600), 600, "an endless wait is not a wait")
        expectEqual(Runner.wait(.nan, otherwise: 600), 600, "nor is no number")
        expectEqual(Runner.wait(-5, otherwise: 600), 60, "never at once")
        expectEqual(Runner.wait(1e12, otherwise: 600), 86_400, "never longer than a day")
        expectEqual(Runner.wait(120, otherwise: 600), 120, "a sensible wait is kept")
    }

    static func testRunnerEndsThePassAndGivesUpInTime() async {
        // Strava's limit is shared by all riders. When it says wait, the other
        // rides wait too instead of each sending its whole file.
        let ids = (0..<4).map { _ in UUID() }
        var world = UploadWorld()
        var ledger = ledgerWithRides(ids)
        world.answer(429, "{}")
        var blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: world.environment(for: ids[0]))
        expectEqual(blocker, .waiting, "the pass ends")
        expectEqual(world.uploads, 1, "one file, not four")
        expectEqual(ledger.records.filter { $0.state == .pending }.count, 4, "all four still wait")

        // Without a network no ride is given up, however often it is tried.
        world = UploadWorld()
        ledger = ledgerWithOneRide(ids[0])
        for round in 0..<12 {
            world.now = at(700 + Double(round) * 601)
            world.fail(.notSent)
            await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: world.environment(for: ids[0]))
        }
        expectEqual(ledger[ids[0]]?.state, .pending, "still waiting for a network")
        expectEqual(ledger[ids[0]]?.attempts, 0, "nothing left the phone")

        // A file that Strava keeps answering without taking is not sent for ever.
        world = UploadWorld()
        ledger = ledgerWithOneRide(ids[0])
        for round in 0..<12 {
            world.now = at(700 + Double(round) * 1_801)
            world.answer(401, #"{"message":"Authorization Error"}"#)
            blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: world.environment(for: ids[0]))
        }
        expectEqual(world.uploads, StravaRideUploadLedger.maximumAttempts, "a handful of files at most")
        expectEqual(ledger[ids[0]]?.state, .failed, "then the ride is given up")
        expect(ledger.requestByRider(ids[0], now: world.now), "until the rider asks again")
        expectEqual(ledger[ids[0]]?.attempts, 0, "which starts the count afresh")

        // A route that is only partly on the phone is waited for like a missing one.
        world = UploadWorld()
        ledger = ledgerWithOneRide(ids[0])
        var arriving = sampleRide()
        arriving.routeIsComplete = false
        world.ride = .success(arriving)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: world.environment(for: ids[0]))
        expectEqual(ledger[ids[0]]?.state, .waitingForRoute, "half a route is not sent")
        expect(world.requests.isEmpty, "nothing leaves")
        world.now = at(120 + StravaRideUploadLedger.routeWaitSeconds + 1)
        world.answer(201, #"{"id":3,"activity_id":4}"#)
        await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: world.environment(for: ids[0]))
        expectEqual(ledger[ids[0]]?.state, .done, "after six hours it goes with what there is")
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
        for code in [URLError.Code.notConnectedToInternet, .cannotConnectToHost, .dataNotAllowed, .callIsActive] {
            expectEqual(Transport.failure(for: URLError(code), bodyBytesSent: 1), .noAnswer,
                        "\(code.rawValue) after part of the file left is no proof either")
        }

        // The watch refuses redirects and counts what left the phone.
        let watch = StravaRideUploadTaskWatch()
        let idle = URLSession(configuration: .ephemeral)
        let task = idle.dataTask(with: URL(string: "https://www.strava.com/api/v3/uploads")!)
        let elsewhere = URLRequest(url: URL(string: "https://example.com/")!)
        let redirect = HTTPURLResponse(
            url: URL(string: "https://www.strava.com/api/v3/uploads")!, statusCode: 307,
            httpVersion: nil, headerFields: ["Location": "https://example.com/"]
        )!
        let followed = FollowedRedirect()
        watch.urlSession(idle, task: task, willPerformHTTPRedirection: redirect, newRequest: elsewhere) {
            followed.set($0)
        }
        expect(followed.wasAsked && followed.request == nil, "a redirect is never followed")
        expectEqual(watch.bodyBytesSent, 0, "nothing sent yet")
        watch.urlSession(idle, task: task, didSendBodyData: 512, totalBytesSent: 512, totalBytesExpectedToSend: 2_048)
        watch.urlSession(idle, task: task, didSendBodyData: 512, totalBytesSent: 1_024, totalBytesExpectedToSend: 2_048)
        expectEqual(watch.bodyBytesSent, 1_024, "counts the file as it leaves")
        task.cancel()
        idle.invalidateAndCancel()

        let send = Transport.send(using: Transport.makeSession())
        for address in ["http://www.strava.com/api/v3/uploads", "https://strava.example/api/v3/uploads",
                        "https://www.strava.com.example/api/v3/uploads", "https://notstrava.com/api/v3/uploads",
                        "https://evilwww.strava.com/api/v3/uploads", "https://strava.com/api/v3/uploads",
                        "https://www.strava.com:8443/api/v3/uploads", "https://rider@www.strava.com/api/v3/uploads",
                        "https://www.strava.com@example.com/api/v3/uploads"] {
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

            let stored = String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self)
            expect(stored.contains(#""schemaVersion":1"#), "the file names its layout")
            try Data(stored.replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":2"#).utf8)
                .write(to: store.fileURL)
            expectEqual(try store.load(), StravaRideUploadStoredState(),
                        "a layout this app does not know means upload is off")
            // A file written before a value was added still opens: later
            // additions must be optional, or every rider would start over.
            let older = stored
                .replacingOccurrences(of: #","forgottenThrough":[0-9.]+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #""acceptedAt":[0-9.]+,"#, with: "", options: .regularExpression)
            try Data(older.utf8).write(to: store.fileURL)
            expectEqual(try store.load().ledger[id]?.state, .done, "a file without the newer values still opens")

            var next = state.ledger
            next.recordID = UUID()
            next.revision = UUID()
            expect(store.replaceLedger(next, expectedRevision: nil), "first worker acquires a revision")
            var crossed = next
            crossed.revision = UUID()
            expect(!store.replaceLedger(crossed, expectedRevision: nil), "stale worker cannot overwrite it")
            expectEqual(try store.load().ledger, next, "the winning revision survives")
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
        expectEqual(gunzip(zipped), document, "and opens to the same file")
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
        expect(!ledger.requestByRider(id, now: at(701)), "not even by the rider")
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
        expectEqual(ledger[id]?.attempts, 1, "the count started again when the rider asked")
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
        expect(!ledger.requestByRider(id, now: at(3_002)), "a file Strava has is not sent again while it works on it")
        expect(ledger.automaticWork(now: at(3_003)).isEmpty, "Strava gets a few seconds")
        expectEqual(ledger.automaticWork(now: at(3_007)).count, 1, "then is asked for the result")
        ledger.apply(.accepted(uploadID: 77), to: id, now: at(3_007))
        expect(ledger.automaticWork(now: at(3_030)).isEmpty, "and after that once a minute")
        ledger.apply(.refused("The file is empty."), to: id, now: at(3_100))
        expectEqual(ledger[id]?.state, .failed, "Strava refused it")
        expectEqual(ledger[id]?.detail, "The file is empty.", "with its reason")
        expect(ledger.automaticWork(now: at(900_000)).isEmpty, "a refused ride is not retried on its own")
    }

    static func testLedgerForgetsOldRidesForGood() {
        // Health keeps every ride. A ride whose record was dropped must not
        // come back as a new one, or it would be sent a second time.
        var settings = StravaRideUploadSettings()
        settings.enabledSince = at(-60)
        func candidate(_ id: UUID, endingAt end: TimeInterval) -> StravaRideUploadCandidate {
            .init(workoutID: id, startDate: at(end - 600), endDate: at(end), activeDuration: 600, distanceMeters: 4_000)
        }
        let day: TimeInterval = 86_400
        let old = candidate(UUID(), endingAt: 600)
        let stuck = candidate(UUID(), endingAt: 1_200)
        let recent = candidate(UUID(), endingAt: 91 * day)
        var ledger = StravaRideUploadLedger()
        ledger.note([old, stuck], settings: settings, now: at(1_300))
        for id in [old.workoutID, stuck.workoutID] {
            ledger.apply(.sendStarted(creator: .bicinoOne), to: id, now: at(1_300))
        }
        ledger.apply(.finished(activityID: 1), to: old.workoutID, now: at(1_301))
        ledger.apply(.noAnswer, to: stuck.workoutID, now: at(1_301))

        let future = candidate(UUID(), endingAt: 92 * day)
        expect(ledger.note([old, stuck, recent, future], settings: settings, now: at(91 * day + 60)), "a new ride arrives")
        expect(ledger[future.workoutID] == nil, "a ride that ends in the future is not taken")
        expect(ledger[old.workoutID] == nil, "a ride finished three months ago is forgotten")
        expectEqual(ledger[stuck.workoutID]?.state, .checkStrava, "an open one is kept")
        expectEqual(ledger.forgottenThrough, old.endDate, "and the ledger knows up to when it forgot")
        expect(!ledger.note([old, stuck, recent], settings: settings, now: at(91 * day + 120)), "Health lists it again")
        expect(ledger[old.workoutID] == nil, "and it stays forgotten")
        expectEqual(ledger.automaticWork(now: at(91 * day + 120)).map(\.workoutID), [recent.workoutID], "only the new ride is sent")
        let late = candidate(UUID(), endingAt: 300)
        expect(!ledger.note([late], settings: settings, now: at(91 * day + 180)),
               "a ride from the forgotten time is not sent unasked either")

        // The same when rides are dropped because there are too many.
        ledger = StravaRideUploadLedger()
        let many = (0...StravaRideUploadLedger.maximumRecords).map { candidate(UUID(), endingAt: 1_000 + Double($0) * 700) }
        let end = 1_000 + Double(many.count) * 700
        ledger.note(many, settings: settings, now: at(end))
        for ride in many {
            ledger.apply(.sendStarted(creator: .appOnly), to: ride.workoutID, now: at(end))
            ledger.apply(.finished(activityID: 2), to: ride.workoutID, now: at(end))
        }
        let next = candidate(UUID(), endingAt: end + 700)
        ledger.note(many + [next], settings: settings, now: at(end + 800))
        expectEqual(ledger.records.count, StravaRideUploadLedger.maximumRecords, "the oldest make room")
        expect(ledger[many[0].workoutID] == nil && ledger[many[1].workoutID] == nil, "oldest first")
        expect(!ledger.note(many + [next], settings: settings, now: at(end + 900)), "and none of them returns")
        expectEqual(ledger.automaticWork(now: at(end + 900)).map(\.workoutID), [next.workoutID], "only the new ride is sent")
        let data = try! JSONEncoder().encode(ledger)
        expectEqual(try! JSONDecoder().decode(StravaRideUploadLedger.self, from: data), ledger, "survives being stored")

        // The mark only ever moves forward.
        var later = StravaRideUploadLedger()
        let small = candidate(UUID(), endingAt: 2_000)
        later.note([small], settings: settings, now: at(2_100))
        later.apply(.sendStarted(creator: .appOnly), to: small.workoutID, now: at(2_100))
        later.apply(.finished(activityID: 3), to: small.workoutID, now: at(2_100))
        later.forgottenThrough = at(100 * day)
        later.note([candidate(UUID(), endingAt: 200 * day)], settings: settings, now: at(200 * day + 60))
        expect(later[small.workoutID] == nil, "an older ride is dropped later")
        expectEqual(later.forgottenThrough, at(100 * day), "and the mark does not move back for it")
    }

    static func testForgottenRidesStayForgottenThroughTheStore() {
        // The store does not hand a date back exactly as it got it: about one
        // end time in four returns a hair earlier. A forgotten ride must stay
        // forgotten all the same, with the real store between every step.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("strava-ride-upload-forgotten-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StravaRideUploadStore(fileURL: directory.appendingPathComponent("state.json"))
        func throughTheStore(_ ledger: StravaRideUploadLedger) -> StravaRideUploadLedger {
            var state = StravaRideUploadStoredState()
            state.ledger = ledger
            try! store.save(state)
            return try! store.load().ledger
        }
        let day: TimeInterval = 86_400
        var settings = StravaRideUploadSettings()
        settings.enabledSince = at(-60)
        var shifted = 0
        var earlier = 0
        var returned = 0
        var newRidesLost = 0
        // The first is the review's example; the rest are spread over the
        // fractions of a second, as Health's end times are.
        let ends: [TimeInterval] = [815_000_000.1 - at(0).timeIntervalSinceReferenceDate]
            + (1...600).map { 600 + Double($0) * 0.618_033_988_749_895 }
        for end in ends {
            let ride = StravaRideUploadCandidate(
                workoutID: UUID(), startDate: at(end - 600), endDate: at(end), activeDuration: 600, distanceMeters: 4_000
            )
            var ledger = StravaRideUploadLedger()
            ledger.note([ride], settings: settings, now: at(end + 60))
            ledger.apply(.sendStarted(creator: .bicinoOne), to: ride.workoutID, now: at(end + 60))
            ledger.apply(.finished(activityID: 1), to: ride.workoutID, now: at(end + 61))
            ledger = throughTheStore(ledger)
            if let stored = ledger[ride.workoutID]?.endDate, stored != ride.endDate {
                shifted += 1
                if stored < ride.endDate { earlier += 1 }
            }

            // Three months on a new ride arrives and the old one is dropped.
            let next = StravaRideUploadCandidate(
                workoutID: UUID(), startDate: at(end + 91 * day - 600), endDate: at(end + 91 * day),
                activeDuration: 600, distanceMeters: 4_000
            )
            ledger.note([ride, next], settings: settings, now: at(end + 91 * day + 60))
            ledger = throughTheStore(ledger)
            // Health lists both again, with the end times it always had.
            ledger.note([ride, next], settings: settings, now: at(end + 91 * day + 120))
            if ledger[ride.workoutID] != nil { returned += 1 }
            if ledger[next.workoutID]?.state != .pending { newRidesLost += 1 }
        }
        expect(earlier > 50, "the store does hand dates back earlier (\(earlier) of \(ends.count), \(shifted) changed); otherwise this proves nothing")
        expectEqual(returned, 0, "no forgotten ride returns")
        expectEqual(newRidesLost, 0, "and every new ride is still taken")

        // The margin is small: a ride that ended two seconds after the mark is new.
        var ledger = StravaRideUploadLedger()
        ledger.forgottenThrough = at(1_000)
        expect(ledger.endedInForgottenTime(at(1_000.9)), "within the margin")
        expect(!ledger.endedInForgottenTime(at(1_002)), "past it")
        ledger.forgottenThrough = nil
        expect(!ledger.endedInForgottenTime(at(0)), "nothing forgotten, nothing hidden")
    }

    static func testPausesFromWorkoutEvents() {
        typealias Ride = StravaRideUploadRide
        expectEqual(Ride.pauses(from: [], end: at(100)), [], "no events, no pauses")
        expectEqual(
            Ride.pauses(from: [(at(50), false), (at(10), true), (at(20), true), (at(80), true)], end: at(100)),
            [DateInterval(start: at(10), end: at(50)), DateInterval(start: at(80), end: at(100))],
            "events in any order; a second pause changes nothing; an open pause lasts to the end"
        )
        expectEqual(Ride.pauses(from: [(at(30), false), (at(40), true), (at(40), false)], end: at(100)), [],
                    "a resume without a pause and a pause of no length are nothing")
        expectEqual(Ride.pauses(from: [(at(120), true)], end: at(100)), [], "a pause after the end is nothing")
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
            .duplicate(activityID: 21_234_316), "a duplicate needs verification"
        )
        expectEqual(
            outcome(200, #"{"id":5,"error":"ride.tcx.gz duplicate of <a href='/activities/21234316' target='_blank'>Evening Ride</a>","activity_id":null}"#),
            .duplicate(activityID: 21_234_316), "the same with a link"
        )
        expectEqual(
            outcome(200, #"{"id":5,"error":"duplicate of an earlier upload","activity_id":null}"#),
            .duplicate(activityID: nil), "a duplicate without a number needs verification"
        )
        expectEqual(
            outcome(200, #"{"id":5,"error":"The file is <b>empty</b>.","activity_id":null}"#),
            .unclear, "unrecognized wording cannot prove refusal"
        )
        expectEqual(outcome(400, #"{"message":"Bad Request","errors":[{"resource":"Upload","field":"file","code":"invalid"}]}"#),
                    .refused("Bad Request"), "a rejected request")
        expectEqual(outcome(201, #"{"id":7.1}"#), .unavailable, "fractional identifiers are invalid")
        expectEqual(outcome(201, #"{"id_str":"9007199254740997","id":7}"#),
                    .processing(uploadID: 9_007_199_254_740_997), "prefer exact identifiers")
        expectEqual(outcome(404, "{}"), .unclear, "not found cannot authorize another file")
        expectEqual(outcome(200, #"{"id":7,"status":"The created activity has been deleted."}"#),
                    .deleted, "deletion takes precedence over processing")
        expectEqual(outcome(429, #"{"error":"unknown wording"}"#), .unclear, "no blind retry")
        expectEqual(outcome(400, "not json"), .refused("Strava did not accept the ride (400)."), "no message at all")
        expectEqual(outcome(401, #"{"message":"Authorization Error"}"#), .unauthorized, "token not accepted")
        expectEqual(outcome(403, "{}"), .unauthorized, "no permission to upload")
        expectEqual(outcome(429, "{}", retryAfter: "120"), .rateLimited(retryAfterSeconds: 120), "rate limit with a wait")
        expectEqual(outcome(429, "{}"), .rateLimited(retryAfterSeconds: nil), "rate limit without one")
        for odd in ["inf", "nan", "-5", "1e999", "0x10", " 5", "5.5", "", "1234567",
                    "Wed, 21 Oct 2026 07:28:00 GMT"] {
            expectEqual(outcome(429, "{}", retryAfter: odd), .rateLimited(retryAfterSeconds: nil),
                        "a wait that is not whole seconds (\(odd)) counts as not given")
        }
        expectEqual(outcome(503, "<html>"), .unavailable, "Strava is down")
        expectEqual(outcome(201, "<html>"), .unavailable, "success without a readable answer is not a success")
        expectEqual(outcome(201, #"{"id":true,"activity_id":false}"#), .unavailable, "booleans are not numbers")
        expect(API.duplicateActivity(in: "unrelated") == nil, "not every error is a duplicate")
    }
}
