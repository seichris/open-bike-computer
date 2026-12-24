import Foundation
#if canImport(HealthKit)
import HealthKit
#endif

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
    settings.turnOn(authorizationID: authA, now: at(-60))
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

private nonisolated let authA = "auth_" + String(repeating: "A", count: 32)
private nonisolated let authB = "auth_" + String(repeating: "B", count: 32)
private nonisolated let sendOne = "send_" + String(repeating: "1", count: 32)
private nonisolated let sendTwo = "send_" + String(repeating: "2", count: 32)
private nonisolated let tokenText = String(repeating: "t0", count: 20)
private nonisolated let rideID = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!
private nonisolated let rideExternalID = "bicino-0a1b2c3d-0000-4000-8000-00000000abcd"

private nonisolated func serverAnswer(
    _ kind: StravaRideServerAnswer.Kind, at now: Date, until: Date? = nil,
    claim: StravaRideServerClaim? = nil, reason: String? = nil
) -> StravaRideServerAnswer {
    StravaRideServerAnswer(
        kind: kind, externalID: rideExternalID, reason: reason, until: until, claim: claim,
        receivedAt: now
    )
}

private nonisolated func grantAnswer(_ sendID: String = sendOne, attempt: Int = 1, at now: Date) -> StravaRideServerAnswer {
    var answer = serverAnswer(.grant, at: now)
    answer.authorizationID = authA
    answer.grant = StravaRideGrant(
        sendID: sendID, attempt: attempt, externalID: rideExternalID,
        token: StravaRideUploadToken.validated(accessToken: tokenText, expiresAt: now.addingTimeInterval(3_600))
    )
    return answer
}

private nonisolated func snapshot(
    _ ride: StravaRideUploadRide = sampleRide(), mark: StravaRideRouteMark = .saved,
    heartRate: Bool = true, phone: Bool = false, notAsked: Bool = false
) -> StravaRideHealthSnapshot {
    StravaRideHealthSnapshot(
        ride: ride, routeMark: mark, heartRateExpected: heartRate,
        recordedOnPhone: phone, routePermissionNotAsked: notAsked
    )
}

private nonisolated let connectedA = StravaRideUploadConnection(
    connected: true, authorizationID: authA, mayUpload: true, uploadAvailable: true
)

/// A record with one ride, taken by the switch under authorization A.
private func stateWithRide(_ id: UUID = rideID, endingAt end: TimeInterval = 120) -> StravaRideUploadStoredState {
    var state = StravaRideUploadStoredState()
    state.settings.turnOn(authorizationID: authA, now: at(-60))
    state.ledger.note(
        [.init(workoutID: id, startDate: at(0), endDate: at(end), activeDuration: 90, distanceMeters: 500)],
        settings: state.settings, now: at(700)
    )
    return state
}

/// Scripted stand-ins for Health, Bicino's server and Strava.
private nonisolated final class UploadWorld: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = at(700)
    private var _snapshot: Result<StravaRideHealthSnapshot, StravaRideUploadSourceError> = .success(snapshot())
    private var _sendAnswers: [Result<StravaRideServerAnswer, StravaRideServerError>] = []
    private var _reportAnswers: [Result<StravaRideServerAnswer, StravaRideServerError>] = []
    private var _stateAnswers: [Result<StravaRideStatesAnswer, StravaRideServerError>] = []
    private var _postAnswers: [Result<StravaRideUploadResponse, StravaRideUploadTransportError>] = []
    private var _sendRequests: [StravaRideSendRequestBody] = []
    private var _reports: [StravaRideReportBody] = []
    private var _stateRequests: [StravaRideStatesBody] = []
    private var _posts: [(request: URLRequest, body: Data, saved: StravaRideUploadStoredState?)] = []
    private var _saved: StravaRideUploadStoredState?
    private var _savedJSON: [String] = []
    private var _storeWorks = true
    private var _mayStart = true
    private var _duringPost: (@Sendable () -> Void)?
    private var _statesResponder: (@Sendable (StravaRideStatesBody) -> Result<StravaRideStatesAnswer, StravaRideServerError>)?
    private var _calls: [String] = []

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var now: Date {
        get { locked { _now } }
        set { locked { _now = newValue } }
    }
    var health: Result<StravaRideHealthSnapshot, StravaRideUploadSourceError> {
        get { locked { _snapshot } }
        set { locked { _snapshot = newValue } }
    }
    var storeWorks: Bool {
        get { locked { _storeWorks } }
        set { locked { _storeWorks = newValue } }
    }
    var mayStart: Bool {
        get { locked { _mayStart } }
        set { locked { _mayStart = newValue } }
    }
    /// Runs while the file is on its way, as a rider's tap or a kill would.
    var duringPost: (@Sendable () -> Void)? {
        get { locked { _duringPost } }
        set { locked { _duringPost = newValue } }
    }
    /// Answers ride states by what was asked, instead of the queue.
    var statesResponder: (@Sendable (StravaRideStatesBody) -> Result<StravaRideStatesAnswer, StravaRideServerError>)? {
        get { locked { _statesResponder } }
        set { locked { _statesResponder = newValue } }
    }
    /// The server and Strava calls in order.
    var calls: [String] { locked { _calls } }
    var sendRequests: [StravaRideSendRequestBody] { locked { _sendRequests } }
    var reports: [StravaRideReportBody] { locked { _reports } }
    var stateRequests: [StravaRideStatesBody] { locked { _stateRequests } }
    var posts: [(request: URLRequest, body: Data, saved: StravaRideUploadStoredState?)] { locked { _posts } }
    var saved: StravaRideUploadStoredState? { locked { _saved } }
    var savedJSON: [String] { locked { _savedJSON } }

    func onSend(_ answer: Result<StravaRideServerAnswer, StravaRideServerError>) {
        locked { _sendAnswers.append(answer) }
    }
    func onReport(_ answer: Result<StravaRideServerAnswer, StravaRideServerError>) {
        locked { _reportAnswers.append(answer) }
    }
    func onStates(_ answer: Result<StravaRideStatesAnswer, StravaRideServerError>) {
        locked { _stateAnswers.append(answer) }
    }
    func onPost(_ status: Int, _ json: String, usage: String? = nil, limit: String? = nil) {
        locked {
            _postAnswers.append(.success(.init(
                status: status, body: Data(json.utf8), rateLimitUsage: usage, rateLimitLimit: limit
            )))
        }
    }
    func onPost(_ error: StravaRideUploadTransportError) { locked { _postAnswers.append(.failure(error)) } }

    private func next<T>(_ queue: inout [Result<T, StravaRideServerError>]) throws -> T {
        guard !queue.isEmpty else { throw StravaRideServerError.unavailable }
        return try queue.removeFirst().get()
    }

    func environment() -> StravaRideUploadEnvironment {
        StravaRideUploadEnvironment(
            now: { self.now },
            snapshot: { _ in try self.locked { try self._snapshot.get() } },
            requestSend: { body in
                try self.locked {
                    self._calls.append("send")
                    self._sendRequests.append(body)
                    return try self.next(&self._sendAnswers)
                }
            },
            report: { body in
                try self.locked {
                    self._calls.append("report")
                    self._reports.append(body)
                    return try self.next(&self._reportAnswers)
                }
            },
            rideStates: { body in
                let responder = self.locked {
                    self._calls.append("states")
                    self._stateRequests.append(body)
                    return self._statesResponder
                }
                if let responder { return try responder(body).get() }
                return try self.locked { try self.next(&self._stateAnswers) }
            },
            post: { request, body in
                self.duringPost?()
                return try self.locked {
                    self._calls.append("post")
                    self._posts.append((request, body, self._saved))
                    guard !self._postAnswers.isEmpty else { throw StravaRideUploadTransportError.noAnswer }
                    return try self._postAnswers.removeFirst().get()
                }
            },
            save: { state in
                self.locked {
                    guard self._storeWorks else { return false }
                    self._saved = state
                    if let data = try? StravaRideUploadStore.encoder.encode(state) {
                        self._savedJSON.append(String(decoding: data, as: UTF8.self))
                    }
                    return true
                }
            },
            mayStartFile: { self.mayStart }
        )
    }
}

/// A value a scripted stand-in fills in from another thread.
private nonisolated final class Captured<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value?
    var value: Value? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

/// A record file in a fresh folder, and a keeper that has read it.
private func keeperWith(_ state: StravaRideUploadStoredState) -> (StravaRideUploadRecordKeeper, StravaRideUploadStore, URL) {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("strava-ride-upload-\(UUID().uuidString)", isDirectory: true)
    let store = StravaRideUploadStore(fileURL: folder.appendingPathComponent("state.json"))
    try? store.save(state)
    let keeper = StravaRideUploadRecordKeeper(store: store)
    try? keeper.load(now: at(700))
    return (keeper, store, folder)
}

private nonisolated let rideCandidate = StravaRideUploadCandidate(
    workoutID: rideID, startDate: at(0), endDate: at(120), activeDuration: 90, distanceMeters: 500
)

@main
struct StravaRideUploadTests {
    @MainActor static func testBackgroundExecution() {
        let answers = StravaHealthWakeAnswers()
        var first = 0, second = 0
        let a = answers.enqueue { first += 1 }
        let b = answers.enqueue { second += 1 }
        answers.complete(b)
        expect(first == 0 && second == 1, "a queued delivery has an independent deadline")
        answers.completeAll()
        answers.complete(a)
        answers.completeAll()
        expect(first == 1 && second == 1, "expiration and late completions answer each wake once")
        for active in [true, false] {
            for seconds in [0.0, 19.99, 20, 45] {
                expect(!StravaUploadExecution.canStart(recording: true, active: active, backgroundSeconds: seconds),
                       "no upload during a ride")
                expectEqual(StravaUploadExecution.canStart(recording: false, active: active, backgroundSeconds: seconds),
                            active || seconds >= 20, "minimum background time")
            }
        }
        expect(StravaRideUploadToken.validated(accessToken: tokenText + "\n", expiresAt: nil) == nil,
               "a token must end before any newline")
    }

    static func testGrantReplayAndInterruptedWrite() async {
        let world = UploadWorld()
        var state = stateWithRide()
        world.onSend(.failure(.unavailable))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        let oldRequest = state.ledger[rideID]?.requestID
        expect(oldRequest != nil, "persist the request identity before calling the server")
        var environment = world.environment()
        environment.save = { $0.ledger[rideID]?.send == nil }
        world.onSend(.success(grantAnswer(at: world.now)))
        let blocker = await StravaRideUploadRunner.run(&state, connection: connectedA, environment: environment)
        expectEqual(world.sendRequests.last?.requestId, oldRequest, "a lost answer replays the original request")
        expectEqual(blocker, .storage, "a stale writer cannot acquire a grant")
        expect(world.posts.isEmpty && world.reports.isEmpty, "a competing writer cannot use or release that grant")

        let (owner, store, folder) = keeperWith(stateWithRide())
        defer { try? FileManager.default.removeItem(at: folder) }
        let stale = StravaRideUploadRecordKeeper(store: store)
        try? stale.load(now: world.now)
        owner.mutate { $0.settings.minimumDistanceMeters = 2000 }
        stale.mutate { $0.settings.minimumDistanceMeters = 100 }
        expect(stale.hasStorageError, "a stale keeper fails closed")
        expectEqual((try? store.load())?.settings.minimumDistanceMeters, 2000, "the newer intent survives")
    }

    static func main() async {
        testBackgroundExecution()
        await testGrantReplayAndInterruptedWrite()
        testOutcomeTableMatchesTheSharedAnswers()
        testTheMergedCoresSixMistakesAreGone()
        testAnswerDocumentsAndTheirLimits()
        testStravaTextIsUnescapedAsTheServerDoes()
        testLimitWindowFromTheAnswersHeaders()
        testServerWireShapes()
        testServerAnswersAreCheckedBeforeUse()
        testTokenIsCheckedAndNeverPrintedOrStored()
        await testRunnerSendsOnAGrantAndReportsUntilTheServerHasIt()
        await testADuplicateIsReportedAndNeverTakenAsOnStrava()
        await testA503AndALostAnswerAreUnclear()
        await testWhatTookNothingFreesTheRide()
        await testNoCountOfTries()
        await testAGrantThatCannotBeUsedGoesBackAsNeverStarted()
        await testARestartInTheMiddleOfASend()
        await testAReportTheServerDoesNotKnow()
        await testRunnerWaitsForPiecesAndPermission()
        await testNothingOlderThan90DaysGoesUnasked()
        await testRideStatesFromTheServer()
        await testServerCallsThatFail()
        await testA1RiderActionsDuringAPassNeverOverwriteIt()
        await testA1AClearedRecordIsNotWrittenBack()
        await testA2AReportOutlivesAnAuthorizationChange()
        await testA3HeldRidesGoOnUnderTheirOwnAuthorization()
        testA4AGrantIsNotJudgedOnThePhonesClock()
        await testA4AGrantThePhoneCannotUseGoesBack()
        testA5AClockSetBackKeepsAReportsEvidence()
        await testW1RideTimesTheServerRefuses()
        testW2ReferencesWithLeadingZeros()
        await testADuplicateOnA2xxCarriesItsUpload()
        await testARideSentWithoutHeartRateSaysSo()
        testAnotherActivityWithoutAClaim()
        testANewAnswerKindLeavesOneRideAlone()
        testAnUnknownEndingStillEnds()
        testPiecesOfARide()
        testReasonsAndWaits()
        testClaimsHold24HoursOnThePhonesClock()
        testRidesAreBoundToTheirAuthorization()
        testTheSwitchFollowsTheConnection()
        testRiderActionsAndRows()
        testLedgerOnlyTakesRidesAfterTheSwitchWasTurnedOn()
        testEarlyEmptyRideRecheckedOnce()
        testRetentionAndForgottenRides()
        testStoreCarriesOverTheOldFormatWithoutItsText()
        testStoreKeepsItsOwnRecordID()
        testRouteMarkWords()
        await testTransportOnlyTalksToStravaAndKnowsWhatWasNotSent()
        testSegmentsFollowPausesAndDropBadPoints()
        testTCXCarriesTheDeviceNameAndHealthTotals()
        testGPXAndRidesWithoutARoute()
        testTimestampsAndNumbersIgnoreTheRegion()
        testGzipRoundTrip()
        testPausesFromWorkoutEvents()
        testConnectionLogDecidesTheDeviceName()
        testUploadRequestAndBody()
        if failures > 0 {
            print("\(failures) Strava ride upload check(s) failed")
            exit(1)
        }
        print("Strava ride upload tests passed")
    }

    // MARK: Strava's answers

    static func testOutcomeTableMatchesTheSharedAnswers() {
        struct Fixture: Decodable {
            struct Expected: Decodable {
                let outcome: String
                let activityId: String?
                let uploadId: String?
            }

            struct Case: Decodable {
                let name: String
                let httpStatus: Int
                let body: String
                let post: Expected
            }

            let schema: Int
            let knownFileProblems: [String]
            let cases: [Case]
        }
        guard let data = FileManager.default.contents(atPath: "protocol/fixtures/strava-upload-outcomes-v1.json"),
              let fixture = try? JSONDecoder().decode(Fixture.self, from: data) else {
            expect(false, "the shared answers can be read")
            return
        }
        expectEqual(fixture.schema, 1, "fixture schema")
        expectEqual(fixture.knownFileProblems, StravaRideUploadAPI.knownFileProblems, "the same known file problems")
        expect(fixture.cases.count >= 101, "every shared answer is here")
        for name in [
            "an escaped backslash before a closing quote, then an answer nested deeper than 32",
            "a combining mark right after a quote keeps brackets inside the string",
        ] {
            expect(fixture.cases.contains { $0.name == name }, "the shared answers include: \(name)")
        }
        var outcomes = Set<String>()
        for item in fixture.cases {
            let answer = StravaRideUploadAPI.classifyPost(httpStatus: item.httpStatus, body: Data(item.body.utf8))
            outcomes.insert(answer.outcome.rawValue)
            expectEqual(answer.outcome.rawValue, item.post.outcome, "\(item.name): outcome")
            expectEqual(answer.activityID, item.post.activityId, "\(item.name): activity")
            expectEqual(answer.uploadID, item.post.uploadId, "\(item.name): upload")
        }
        expect(outcomes.isSubset(of: Set(StravaRideSendOutcome.allCases.map(\.rawValue))),
               "every post outcome is one the phone can report")

        // Counting nesting over Swift's Characters joins a quote and the mark
        // after it, so the quote would not open the string.
        if let item = fixture.cases.first(where: { $0.name.hasPrefix("a combining mark") }) {
            var depth = 0, deepest = 0, inString = false
            for character in item.body {
                if character == "\"" { inString.toggle() } else if !inString && character == "[" {
                    depth += 1
                    deepest = max(deepest, depth)
                }
            }
            expect(deepest > StravaRideUploadAPI.maximumAnswerDepth, "the case catches a Character-based count")
            expectEqual(StravaRideUploadAPI.nestingDepth(Array(item.body.utf8)), 1, "bytes see the string")
        }
    }

    static func testTheMergedCoresSixMistakesAreGone() {
        typealias API = StravaRideUploadAPI
        // 1. A "not found" is not a refusal.
        expectEqual(API.classifyPost(httpStatus: 404, body: Data()).outcome, .unclear, "404 is unclear")
        expectEqual(
            API.classifyPost(httpStatus: 404, body: Data(#"{"message":"Record Not Found","errors":[]}"#.utf8)).outcome,
            .unclear, "404 with Strava's envelope is unclear"
        )
        // 2. The deleted wording is not "still processing".
        let deleted = API.classifyPost(httpStatus: 200, body: Data(
            #"{"id":5,"error":null,"status":"The created activity has been deleted.","activity_id":7}"#.utf8
        ))
        expectEqual(deleted, StravaUploadAnswer(outcome: .deletedOnStrava), "deleted, even beside an activity ID")
        // 3. A duplicate is reported, with the activity it names.
        let duplicate = API.classifyPost(httpStatus: 400, body: Data(
            #"{"id":5,"error":"x.tcx duplicate of <a href='/activities/9007199254740993'>ride</a>","status":"There was an error processing your activity."}"#.utf8
        ))
        expectEqual(duplicate, StravaUploadAnswer(outcome: .duplicate, activityID: "9007199254740993"),
                    "a duplicate keeps the full activity number")
        // 4. A 503 leaves open whether Strava took the file.
        expectEqual(API.classifyPost(httpStatus: 503, body: Data()).outcome, .unclear, "503 is unclear")
        expectEqual(API.classifyPost(httpStatus: 500, body: Data("oops".utf8)).outcome, .unclear, "500 is unclear")
        // 5 and 6 are covered by the record tests: no wording kept, no count of tries.
        expect(!StravaRideSendOutcome.unclear.stravaTookNothing, "unclear never frees a ride")
        expectEqual(
            Set(StravaRideSendOutcome.allCases.filter(\.stravaTookNothing)),
            [.neverStarted, .tokenRefused, .rateLimited, .fileNotAccepted, .fileUnreadable],
            "the five outcomes that took nothing"
        )
        let ready = API.classifyPost(httpStatus: 201, body: Data(
            #"{"id":9007199254740995,"id_str":"x","error":null,"activity_id":12345678901234567890}"#.utf8
        ))
        expectEqual(ready, StravaUploadAnswer(
            outcome: .onStrava, activityID: "12345678901234567890", uploadID: "9007199254740995"
        ), "IDs past 53 bits keep their digits")
        expectEqual(
            API.classifyPost(httpStatus: 201, body: Data(#"{"id":5.0,"error":null}"#.utf8)).outcome, .unclear,
            "a number with a fraction is no upload ID"
        )
        expectEqual(
            API.classifyPost(httpStatus: 201, body: Data(#"{"id":true,"error":null}"#.utf8)).outcome, .unclear,
            "nor is a boolean"
        )
    }

    static func testAnswerDocumentsAndTheirLimits() {
        typealias API = StravaRideUploadAPI
        func nested(_ depth: Int) -> String {
            #"{"id": 5, "error": null, "n": "# + String(repeating: "[", count: depth - 1)
                + String(repeating: "]", count: depth - 1) + "}"
        }
        expectEqual(API.classifyPost(httpStatus: 201, body: Data(nested(32).utf8)).outcome, .beingConfirmed, "32 deep")
        expectEqual(API.classifyPost(httpStatus: 201, body: Data(nested(33).utf8)).outcome, .unclear, "33 deep")
        expectEqual(API.nestingDepth(Array(#"{"a":"\\"}"#.utf8)), 1, "an escaped backslash ends with the quote")
        expectEqual(API.nestingDepth(Array(#"{"a":"\"[["}"#.utf8)), 1, "an escaped quote does not end the string")
        let big = #"{"id": 5, "error": null, "pad": ""# + String(repeating: "x", count: 64 * 1_024) + "\"}"
        expectEqual(API.classifyPost(httpStatus: 201, body: Data(big.utf8)).outcome, .unclear, "over 64 KiB")
        expectEqual(API.classifyPost(httpStatus: 201, body: Data([0x7B, 0xFF, 0x7D])).outcome, .unclear, "not UTF-8")
        expectEqual(API.classifyPost(httpStatus: 201, body: Data("[5]".utf8)).outcome, .unclear, "not an object")
        expectEqual(API.answerDocument(Data(#"{"id": 1, "id": 7}"#.utf8))["id"], .integer("7"), "the last key wins")
        expectEqual(API.answerDocument(Data(#"{"x": NaN, "y": -Infinity, "id": 3}"#.utf8))["id"], .integer("3"),
                    "NaN and Infinity are read as Python reads them")
        expectEqual(API.answerDocument(Data("{\"a\": \"line\nbreak\"}".utf8)), [:], "a raw control character is no JSON")
        expectEqual(API.answerDocument(Data(#"{"a": 1,}"#.utf8)), [:], "a trailing comma is no JSON")
        expectEqual(API.answerDocument(Data(#"{"a": 01}"#.utf8)), [:], "nor a leading zero")
        expectEqual(API.answerDocument(Data(#"{"a": "😀"}"#.utf8))["a"], .string("\u{1F600}"),
                    "a surrogate pair is one character")
    }

    static func testStravaTextIsUnescapedAsTheServerDoes() {
        typealias Text = StravaAnswerText
        expectEqual(Text.htmlUnescaped("&lt;a href=&#39;/activities/1&#39;&gt;"), "<a href='/activities/1'>", "entities")
        expectEqual(Text.htmlUnescaped("&#x2F;&#X2f;&#47"), "///", "numeric, with and without the semicolon")
        expectEqual(Text.htmlUnescaped("&amp;lt;"), "&lt;", "one round at a time")
        expectEqual(Text.htmlUnescaped("&ampx &notanentity; &"), "&x &notanentity; &", "longest known prefix")
        expectEqual(Text.htmlUnescaped("&#0;&#x110000;&#xD800;&#128;&#x7f;"), "\u{FFFD}\u{FFFD}\u{FFFD}\u{20AC}",
                    "forbidden references as Python replaces them")
        expectEqual(Text.jsonUnescaped("duplicate\\u0020of \\/activities\\/5 \\\\u0041 \\x"),
                    "duplicate of /activities/5 \\u0041 \\x", "JSON escapes left in the text, one round")
    }

    static func testLimitWindowFromTheAnswersHeaders() {
        typealias API = StravaRideUploadAPI
        expectEqual(API.limitWindow(usage: "200,1000", limit: "200,2000"), .quarterHour, "the quarter hour is full")
        expectEqual(API.limitWindow(usage: "100, 2000", limit: "200, 2000"), .day, "the day is full")
        expectEqual(API.limitWindow(usage: "200,2000", limit: "200,2000"), .day, "both: the day decides")
        expectEqual(API.limitWindow(usage: "10,10", limit: "200,2000"), nil, "neither is full")
        for (usage, limit) in [(nil, "1,1"), ("1,1", nil), ("x,1", "1,1"), ("1", "1"), ("1,1,1", "1,1,1"), ("-1,5", "1,1")] {
            expectEqual(API.limitWindow(usage: usage, limit: limit), nil, "unusable headers name no window")
        }
    }

    // MARK: Bicino's server

    static func testServerWireShapes() {
        let send = StravaRideSendRequestBody(
            workoutId: StravaRideServerAPI.workoutID(rideID),
            startedAt: StravaRideServerAPI.timestamp(at(0)),
            endedAt: StravaRideServerAPI.timestamp(at(120)),
            authorizationId: authA, recordId: "record-0123456789ab",
            earlierSendStarted: true, riderAsked: false, riderChoseAccount: true, requestId: rideID
        )
        expectEqual(
            String(decoding: StravaRideServerAPI.encode(send), as: UTF8.self),
            #"{"authorizationId":"\#(authA)","earlierSendStarted":true,"endedAt":"2026-12-11T14:42:00.000Z","#
                + #""recordId":"record-0123456789ab","requestId":"\#(rideID.uuidString)","riderAsked":false,"riderChoseAccount":true,"#
                + #""startedAt":"2026-12-11T14:40:00.000Z","workoutId":"0a1b2c3d-0000-4000-8000-00000000abcd"}"#,
            "a send request carries exactly the server's keys"
        )
        let report = StravaRideReportBody(
            sendId: sendOne, recordId: "record-0123456789ab", outcome: "rateLimited",
            uploadId: nil, activityId: nil, limitWindow: "day"
        )
        expectEqual(
            String(decoding: StravaRideServerAPI.encode(report), as: UTF8.self),
            #"{"limitWindow":"day","outcome":"rateLimited","recordId":"record-0123456789ab","sendId":"\#(sendOne)"}"#,
            "a report leaves out the numbers it does not have"
        )
        let states = StravaRideStatesBody(
            authorizationId: authA,
            rides: [.init(workoutId: "w", startedAt: "s", endedAt: "e")], look: true
        )
        expectEqual(
            String(decoding: StravaRideServerAPI.encode(states), as: UTF8.self),
            #"{"authorizationId":"\#(authA)","look":true,"rides":[{"endedAt":"e","startedAt":"s","workoutId":"w"}]}"#,
            "ride states"
        )
        expect(StravaRideServerAPI.isRecordID(StravaRideUploadStoredState.newRecordID()), "a record ID the server accepts")
        expect(StravaRideServerAPI.isAuthorizationID(authA) && !StravaRideServerAPI.isAuthorizationID("auth_x"),
               "authorization IDs")
    }

    static func testServerAnswersAreCheckedBeforeUse() {
        let now = at(0)
        let expires = StravaRideServerAPI.timestamp(now.addingTimeInterval(3_600))
        let grant = #"{"answer":"grant","authorizationId":"\#(authA)","sendId":"\#(sendOne)","attempt":2,"#
            + #""externalId":"\#(rideExternalID)","accessToken":"\#(tokenText)","tokenExpiresAt":"\#(expires)"}"#
        let decoded = try? StravaRideServerAnswer.decode(Data(grant.utf8), receivedAt: now)
        expectEqual(decoded?.kind, .grant, "a grant")
        expectEqual(decoded?.grant?.sendID, sendOne, "with its send")
        expectEqual(decoded?.grant?.attempt, 2, "attempt")
        expectEqual(decoded?.grant?.externalID, rideExternalID, "the name the ride goes under")
        expectEqual(decoded?.grant?.token?.accessToken, tokenText, "and the rider's token")
        for bad in [
            grant.replacingOccurrences(of: sendOne, with: "send_short"),
            grant.replacingOccurrences(of: rideExternalID, with: "bicino-other"),
            grant.replacingOccurrences(of: #""attempt":2"#, with: #""attempt":0"#),
            #"{"answer":"somethingNew"}"#,
            #"{"answer":"notSent","reason":"Strava said: no"}"#,
            #"{"answer":"waitUntil"}"#,
            #"{"answer":"alreadyOnStrava","claim":{"activityId":"0","confirmedSecondsAgo":5}}"#,
        ] {
            expect((try? StravaRideServerAnswer.decode(Data(bad.utf8), receivedAt: now)) == nil,
                   "refused: \(bad.prefix(60))")
        }
        let onStrava = try? StravaRideServerAnswer.decode(Data(
            #"{"answer":"alreadyOnStrava","externalId":"\#(rideExternalID)","claim":{"activityId":"9007199254740993","confirmedSecondsAgo":60}}"#.utf8
        ), receivedAt: now)
        expectEqual(onStrava?.claim, StravaRideServerClaim(activityID: "9007199254740993", confirmedSecondsAgo: 60),
                    "a claim with its age")
        let notSent = try? StravaRideServerAnswer.decode(Data(#"{"answer":"notSent","reason":"fileNotAccepted"}"#.utf8),
                                                       receivedAt: now)
        expectEqual(notSent?.reason, "fileNotAccepted", "a reason is one of the server's codes")
        let statesJSON = #"{"authorizationId":"\#(authA)","rides":[{"workoutId":"0a1b2c3d-0000-4000-8000-00000000abcd","answer":"unknown"},"#
            + #"{"workoutId":"0a1b2c3d-0000-4000-8000-00000000abce","answer":"pending","externalId":"\#(rideExternalID)","until":"2026-12-11T15:00:00Z"}]}"#
        let states = try? StravaRideServerAnswer.decodeStates(Data(statesJSON.utf8), receivedAt: now)
        expectEqual(states?.rides.count, 2, "ride states")
        expectEqual(states?.rides.first?.workoutID, rideID, "by workout")
        expectEqual(states?.rides.last?.answer.until, at(1_200), "a wait")
        expect((try? StravaRideServerAnswer.decodeStates(Data(
            #"{"authorizationId":"\#(authA)","rides":[{"workoutId":"0a1b2c3d-0000-4000-8000-00000000abcd","answer":"grant"}]}"#.utf8
        ), receivedAt: now)) == nil, "ride states never carry a grant")
    }

    static func testTokenIsCheckedAndNeverPrintedOrStored() {
        let now = at(0)
        func token(_ value: String = tokenText) -> StravaRideUploadToken? {
            StravaRideUploadToken.validated(accessToken: value, expiresAt: now.addingTimeInterval(6 * 3_600))
        }
        expectEqual(token()?.accessToken, tokenText, "a plain token is accepted")
        for bad in ["", "short", "has space in it 1234567", "line\nbreak-1234567890", "quote\"1234567890123456",
                    String(repeating: "a", count: 513)] {
            expect(token(bad) == nil, "\(bad.prefix(12)) cannot go into a request header")
        }
        let printed = token().map { "\($0) \(String(reflecting: $0))" } ?? ""
        expect(!printed.contains("t0t0"), "the token is never printed")
        for file in ["StravaRideUploadStore.swift", "StravaRideUploadLedger.swift"] {
            let source = (try? String(
                contentsOfFile: "ios-app/BikeComputer/BikeComputer/Services/" + file, encoding: .utf8
            )) ?? "accessToken"
            expect(!source.contains("accessToken") && !source.contains("Bearer"), "\(file) stores no token")
        }
    }

    // MARK: Passes

    static func testRunnerSendsOnAGrantAndReportsUntilTheServerHasIt() async {
        let world = UploadWorld()
        var state = stateWithRide()
        world.onSend(.success(grantAnswer(at: world.now)))
        world.onPost(201, #"{"id":16486788,"id_str":"16486788","error":null,"status":"Your activity is still being processed.","activity_id":null}"#)
        world.onReport(.failure(.unavailable))
        let blocker = await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(blocker, .waiting, "the report could not be delivered")
        expectEqual(world.sendRequests.count, 1, "one send request")
        let request = world.sendRequests.first
        expectEqual(request?.workoutId, "0a1b2c3d-0000-4000-8000-00000000abcd", "the workout")
        expectEqual(request?.authorizationId, authA, "the authorization the ride is bound to")
        expectEqual(request?.recordId, state.recordID, "this record file")
        expectEqual(request?.earlierSendStarted, false, "no earlier send")
        expectEqual(request?.riderAsked, false, "the switch took it")
        expectEqual(world.posts.count, 1, "one post")
        expectEqual(world.posts.first?.saved?.ledger[rideID]?.state, .sending, "sending was stored before the post")
        expectEqual(world.posts.first?.saved?.ledger[rideID]?.send?.sendID, sendOne, "with its grant")
        expectEqual(world.posts.first?.request.value(forHTTPHeaderField: "Authorization"), "Bearer \(tokenText)",
                    "the grant's token goes to Strava")
        expect(String(decoding: world.posts.first?.body ?? Data(), as: UTF8.self).contains(rideExternalID),
               "under the name the server gave")
        expectEqual(state.ledger[rideID]?.send?.report?.outcome, .beingConfirmed, "the report waits")
        expectEqual(state.ledger[rideID]?.send?.report?.uploadID, "16486788", "with Strava's number")
        expect(!world.savedJSON.contains { $0.contains(tokenText) }, "the token is never stored")
        expect(!world.savedJSON.contains { $0.lowercased().contains("still being processed") },
               "nor Strava's wording")

        // The next pass delivers the report first, and sends nothing again.
        world.onReport(.success(serverAnswer(.beingConfirmed, at: world.now)))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(world.reports.count, 2, "the same report again")
        expectEqual(world.reports.last?.outcome, "beingConfirmed", "its outcome")
        expectEqual(world.reports.last?.uploadId, "16486788", "its number")
        expectEqual(world.reports.last?.sendId, sendOne, "its send")
        expectEqual(world.reports.last?.recordId, state.recordID, "from this record file")
        expectEqual(state.ledger[rideID]?.state, .confirming, "the server settles it")
        expect(state.ledger[rideID]?.send == nil, "the send is done")
        expectEqual(world.posts.count, 1, "never posted twice")
        expectEqual(world.sendRequests.count, 1, "nor asked again while being confirmed")

        // The server's answer later: on Strava, with a link for 24 hours.
        world.onStates(.success(StravaRideStatesAnswer(authorizationID: authA, rides: [
            (rideID, serverAnswer(.alreadyOnStrava, at: world.now,
                                  claim: StravaRideServerClaim(activityID: "77", confirmedSecondsAgo: 30))),
        ])))
        await StravaRideUploadRunner.refreshStates(&state, connection: connectedA, look: true, environment: world.environment())
        expectEqual(world.stateRequests.last?.look, true, "the rides section is on screen")
        expectEqual(state.ledger[rideID]?.state, .done, "on Strava")
        let row = state.ledger[rideID]?.row(at: world.now)
        expectEqual(row?.activityID, "77", "with its link")
        expectEqual(row?.linkValidUntil, world.now.addingTimeInterval(24 * 3_600 - 30), "for 24 hours from Strava's confirmation")
    }

    static func testADuplicateIsReportedAndNeverTakenAsOnStrava() async {
        let world = UploadWorld()
        var state = stateWithRide()
        world.onSend(.success(grantAnswer(at: world.now)))
        world.onPost(400, #"{"id":5,"error":"x.tcx duplicate of activity 4242","status":"There was an error processing your activity."}"#)
        world.onReport(.failure(.unavailable))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(state.ledger[rideID]?.state, .sending, "the phone does not decide what a duplicate means")
        expectEqual(state.ledger[rideID]?.send?.report?.outcome, .duplicate, "it reports it")
        expectEqual(state.ledger[rideID]?.send?.report?.activityID, "4242", "with the activity it names")
        expectEqual(state.ledger[rideID]?.send?.report?.uploadID, nil, "a refused answer carries no upload")
        world.onReport(.success(serverAnswer(.otherActivityOnStrava, at: world.now,
                                             claim: StravaRideServerClaim(activityID: "4242", confirmedSecondsAgo: 0))))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(world.reports.last?.activityId, "4242", "reported with its number")
        expectEqual(state.ledger[rideID]?.state, .otherActivity, "the server's word decides")
        expectEqual(state.ledger[rideID]?.row(at: world.now).actions, [], "while the claim holds, no send")
        world.now = world.now.addingTimeInterval(25 * 3_600)
        state.ledger.normalize(now: world.now)
        expectEqual(state.ledger[rideID]?.row(at: world.now).actions, [.sendAgain],
                    "after it ran out: Strava had another activity, Send again")
        expectEqual(state.ledger[rideID]?.claim, nil, "and the other activity's number is gone")
        expectEqual(state.ledger[rideID]?.state, .failed, "Not sent")
        expectEqual(state.ledger[rideID]?.reason, .otherActivityAtThisTime, "Strava had another activity at this time")
    }

    static func testA503AndALostAnswerAreUnclear() async {
        for lost in [false, true] {
            let world = UploadWorld()
            var state = stateWithRide()
            world.onSend(.success(grantAnswer(at: world.now)))
            if lost { world.onPost(.noAnswer) } else { world.onPost(503, "") }
            world.onReport(.success(serverAnswer(.beingConfirmed, at: world.now)))
            await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
            expectEqual(world.reports.first?.outcome, "unclear", lost ? "no answer is unclear" : "a 503 is unclear")
            expectEqual(state.ledger[rideID]?.earlierSendStarted, true, "the ride may be on Strava")
            expectEqual(state.ledger[rideID]?.state, .confirming, "the server settles it")
        }
    }

    static func testWhatTookNothingFreesTheRide() async {
        let world = UploadWorld()
        var state = stateWithRide()
        world.onSend(.success(grantAnswer(at: world.now)))
        world.onPost(.notSent)
        world.onReport(.success(serverAnswer(.pending, at: world.now)))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(world.reports.first?.outcome, "neverStarted", "no byte left")
        expectEqual(state.ledger[rideID]?.state, .pending, "free again")
        expectEqual(state.ledger[rideID]?.earlierSendStarted, false, "and no earlier send on record")

        world.onSend(.success(grantAnswer(sendTwo, attempt: 2, at: world.now)))
        world.onPost(429, #"{"message":"Rate Limit Exceeded"}"#, usage: "100,2000", limit: "200,2000")
        world.onReport(.success(serverAnswer(.pending, at: world.now, until: world.now.addingTimeInterval(3 * 86_400))))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(world.reports.last?.outcome, "rateLimited", "a 429")
        expectEqual(world.reports.last?.limitWindow, "day", "names the window that was full")
        expectEqual(state.ledger[rideID]?.state, .pending, "the ride waits")
        expectEqual(state.ledger[rideID]?.reason, .waitingForStrava, "for Strava")
        expectEqual(state.ledger[rideID]?.nextAttemptAt, world.now.addingTimeInterval(86_400),
                    "never more than a day ahead")
    }

    static func testNoCountOfTries() async {
        let world = UploadWorld()
        var state = stateWithRide()
        for attempt in 1...8 {
            world.onSend(.success(grantAnswer(sendOne, attempt: attempt, at: world.now)))
            if attempt.isMultiple(of: 2) {
                world.onPost(401, #"{"message":"Authorization Error"}"#)
            } else {
                world.onPost(429, "")
            }
            world.onReport(.success(serverAnswer(.pending, at: world.now)))
            await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        }
        expectEqual(world.posts.count, 8, "every grant was used")
        expectEqual(Set(world.reports.map(\.outcome)), ["tokenRefused", "rateLimited"], "refusals and limits")
        expectEqual(state.ledger[rideID]?.state, .pending, "the phone never gives a ride up by itself")
        expect(state.ledger[rideID]?.reason == nil, "and keeps no wording")
    }

    static func testAGrantThatCannotBeUsedGoesBackAsNeverStarted() async {
        for storage in [true, false] {
            let world = UploadWorld()
            var state = stateWithRide()
            world.onSend(.success(grantAnswer(at: world.now)))
            world.onReport(.success(serverAnswer(.pending, at: world.now)))
            if storage { world.storeWorks = false } else { world.mayStart = false }
            let blocker = await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
            expectEqual(blocker, storage ? .storage : .notNow, "the pass stops")
            expectEqual(world.posts.count, 0, "no file left")
            expectEqual(world.reports.first?.outcome, storage ? nil : "neverStarted", "no grant before durable intent, unused grant goes back")
            expectEqual(state.ledger[rideID]?.state, .pending, "the ride is free again")
            expectEqual(state.ledger[rideID]?.earlierSendStarted, false, "with no send on record")
        }
    }

    static func testARestartInTheMiddleOfASend() async {
        let world = UploadWorld()
        var state = stateWithRide()
        state.ledger.startSend(rideID, sendID: sendOne, attempt: 1, externalID: rideExternalID,
                               creator: .bicinoOne, now: world.now)
        // The app stopped while the file was on its way.
        let data = try! StravaRideUploadStore.encoder.encode(state)
        var restarted = StravaRideUploadStore.decode(data)
        expect(restarted.ledger.recoverInterruptedSends(now: world.now), "a send without an outcome is found")
        expectEqual(restarted.ledger[rideID]?.send?.report?.outcome, .unclear, "and is unclear")
        world.onReport(.success(serverAnswer(.couldNotConfirm, at: world.now)))
        await StravaRideUploadRunner.run(&restarted, connection: connectedA, environment: world.environment())
        expectEqual(world.reports.first?.outcome, "unclear", "reported")
        expectEqual(world.sendRequests.count, 0, "never sent again by itself")
        expectEqual(restarted.ledger[rideID]?.state, .couldNotConfirm, "the server's word")
        expectEqual(restarted.ledger[rideID]?.row(at: world.now).actions, [.sendAgain], "only the rider sends it again")
    }

    static func testAReportTheServerDoesNotKnow() async {
        for outcome in [StravaRideSendOutcome.fileNotAccepted, .beingConfirmed] {
            let world = UploadWorld()
            var state = stateWithRide()
            state.ledger.startSend(rideID, sendID: sendOne, attempt: 1, externalID: rideExternalID,
                                   creator: .appOnly, now: world.now)
            state.ledger.recordOutcome(rideID, StravaRidePendingReport(
                outcome: outcome, uploadID: outcome == .beingConfirmed ? "5" : nil, madeAt: world.now
            ))
            world.onReport(.failure(.sendUnknown))
            await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
            expect(state.ledger[rideID]?.send == nil, "the report is dropped")
            expectEqual(state.ledger[rideID]?.state, outcome.stravaTookNothing ? .pending : .couldNotConfirm,
                        "free when Strava took nothing, otherwise not confirmable")
        }
    }

    static func testRunnerWaitsForPiecesAndPermission() async {
        let world = UploadWorld()
        var state = stateWithRide()
        var noRoute = sampleRide()
        noRoute.locations = []
        world.health = .success(snapshot(noRoute))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(state.ledger[rideID]?.state, .waitingForPiece, "the route is waited for")
        expectEqual(state.ledger[rideID]?.reason, .routeNotArrived, "it has not arrived")
        expectEqual(world.sendRequests.count, 0, "nothing asked of the server")

        world.health = .success(snapshot())
        world.onSend(.success(grantAnswer(at: world.now)))
        world.onPost(201, #"{"id":5,"error":null}"#)
        world.onReport(.success(serverAnswer(.beingConfirmed, at: world.now)))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(state.ledger[rideID]?.state, .confirming, "sent with its map once the route is here")
        expect(String(decoding: world.posts.first?.body ?? Data(), as: UTF8.self).contains("tcx.gz"), "as TCX")

        var waiting = stateWithRide()
        var permissionless = connectedA
        permissionless.mayUpload = false
        await StravaRideUploadRunner.run(&waiting, connection: permissionless, environment: world.environment())
        expectEqual(waiting.ledger[rideID]?.state, .waitingForPermission, "without the permission it waits")
        expectEqual(waiting.ledger[rideID]?.row(at: world.now).actions, [.reconnect], "with Reconnect Strava")

        world.health = .failure(.phoneLocked)
        expectEqual(await StravaRideUploadRunner.run(&waiting, connection: connectedA, environment: world.environment()),
                    .phoneLocked, "a locked phone stops the pass")
        world.health = .failure(.workoutMissing)
        await StravaRideUploadRunner.run(&waiting, connection: connectedA, environment: world.environment())
        expectEqual(waiting.ledger[rideID]?.reason, .workoutNotInHealth, "a ride gone from Health")

        var paused = stateWithRide()
        var off = connectedA
        off.uploadAvailable = false
        expectEqual(await StravaRideUploadRunner.run(&paused, connection: off, environment: world.environment()),
                    .uploadPaused, "the server's switch holds upload")
        expectEqual(paused.ledger[rideID]?.state, .pending, "and the ride waits as it was")
    }

    static func testNothingOlderThan90DaysGoesUnasked() async {
        let world = UploadWorld()
        var state = stateWithRide()
        world.now = at(95 * 86_400)
        state.ledger.update(rideID) { $0.firstSeenAt = world.now }
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(state.ledger[rideID]?.state, .failed, "a ride that waited 95 days")
        expectEqual(state.ledger[rideID]?.reason, .waitedLongerThan90Days, "says why")
        expectEqual(state.ledger[rideID]?.row(at: world.now).actions, [.upload], "and offers Upload")
        expectEqual(world.sendRequests.count, 0, "without asking the server")

        let candidate = StravaRideUploadCandidate(workoutID: rideID, startDate: at(0), endDate: at(120),
                                                  activeDuration: 90, distanceMeters: 500)
        expectEqual(state.ledger.requestByRider(candidate, authorizationID: authA, now: world.now), .queued, "Upload")
        world.onSend(.success(serverAnswer(.alreadyOnStrava, at: world.now)))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(world.sendRequests.first?.riderAsked, true, "goes with the rider's request")
        expectEqual(state.ledger[rideID]?.state, .done, "and meets the server's row")

        // The phone's clock says 89 days, the server's says more.
        world.now = at(89 * 86_400)
        world.onSend(.success(serverAnswer(.tooOldToSendUnasked, at: world.now)))
        var unasked = stateWithRide()
        await StravaRideUploadRunner.run(&unasked, connection: connectedA, environment: world.environment())
        expectEqual(unasked.ledger[rideID]?.reason, .waitedLongerThan90Days, "the server's own clock says the same")
    }

    static func testRideStatesFromTheServer() async {
        let world = UploadWorld()
        var state = stateWithRide()
        state.ledger.update(rideID) { $0.move(to: .confirming, now: world.now) }
        let other = UUID()
        state.ledger.note([.init(workoutID: other, startDate: at(200), endDate: at(300), activeDuration: 90,
                                 distanceMeters: 500)], settings: state.settings, now: world.now)
        state.ledger.update(other) { $0.riderAsked = true }
        world.onStates(.success(StravaRideStatesAnswer(authorizationID: authA, rides: [
            (rideID, serverAnswer(.unknown, at: world.now)),
            (other, serverAnswer(.notSent, at: world.now, reason: "fileNotAccepted")),
        ])))
        await StravaRideUploadRunner.refreshStates(&state, connection: connectedA, look: false, environment: world.environment())
        expectEqual(world.stateRequests.first?.rides.count, 2, "both rides asked about")
        expectEqual(world.stateRequests.first?.rides.first?.workoutId, StravaRideServerAPI.workoutID(other), "newest first")
        expectEqual(state.ledger[rideID]?.state, .couldNotConfirm, "a ride the server no longer knows")
        expectEqual(state.ledger[other]?.state, .pending, "the rider's own request is not crossed by a list read")

        world.onStates(.success(StravaRideStatesAnswer(authorizationID: authB, rides: [
            (other, serverAnswer(.needsRiderOK, at: world.now)),
        ])))
        let blocker = await StravaRideUploadRunner.refreshStates(
            &state, connection: connectedA, look: false, environment: world.environment()
        )
        expectEqual(blocker, .connectionChanged, "the phone stands under another authorization")
        expectEqual(state.ledger[other]?.state, .heldForRider, "waiting rides are held for the rider")
        expect(!state.settings.automatic && state.settings.turnedOffByItself, "and the switch went off")
    }

    static func testServerCallsThatFail() async {
        let world = UploadWorld()
        var state = stateWithRide()
        world.onSend(.failure(.notConnected))
        expectEqual(await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment()),
                    .notConnected, "the server says not connected")
        world.onSend(.failure(.requestRefused))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(state.ledger[rideID]?.nextAttemptAt, at(120 + 86_400),
                    "a request the server refuses is asked once more a day after the ride ended")
        expectEqual(state.ledger[rideID]?.state, .pending, "and the ride is not given up yet")
        // W1: and not every day after that.
        world.now = at(120 + 86_400)
        world.onSend(.failure(.requestRefused))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(state.ledger[rideID]?.state, .failed, "refused again: Not sent")
        expectEqual(state.ledger[rideID]?.reason, .requestNotAccepted, "with Bicino's reason")
        expectEqual(state.ledger[rideID]?.row(at: world.now).actions, [.sendAgain], "the rider can send it again")
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(world.sendRequests.count, 3, "and nothing asks the server again by itself")
        expectEqual(await StravaRideUploadRunner.run(&state, connection: .notConnected, environment: world.environment()),
                    .notConnected, "nothing goes without a connection")
    }

    // MARK: Review pass 1

    /// A1: a rider's action or a connection update while the file is on its
    /// way changes the latest stored record, never the one from before the
    /// pass. A kill during the post leaves the send marked, so a restart
    /// reports it instead of asking for a second grant.
    static func testA1RiderActionsDuringAPassNeverOverwriteIt() async {
        let (keeper, store, folder) = keeperWith(stateWithRide())
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = UploadWorld()
        world.onStates(.success(StravaRideStatesAnswer(authorizationID: authA, rides: [])))
        world.onSend(.success(grantAnswer(at: world.now)))
        world.onPost(.noAnswer)
        world.onReport(.failure(.unavailable))
        let answered = Captured<StravaRideRiderRequestResult>()
        let killedHere = Captured<StravaRideUploadStoredState>()
        world.duringPost = {
            answered.value = keeper.mutate {
                $0.ledger.requestByRider(rideCandidate, authorizationID: authA, now: at(700))
            }
            keeper.mutate { $0.settings.minimumDistanceMeters = 42 }
            keeper.mutate { $0.reconcile(with: connectedA, now: at(700)) }
            killedHere.value = try? store.load()
        }
        let blocker = await keeper.runPass(connection: connectedA, look: false, environment: world.environment())
        expectEqual(blocker, .waiting, "the report waits")
        let killed = killedHere.value
        expectEqual(killed?.ledger[rideID]?.state, .sending, "a kill during the post leaves the ride sending")
        expectEqual(killed?.ledger[rideID]?.send?.sendID, sendOne, "with its grant")
        expectEqual(killed?.ledger[rideID]?.earlierSendStarted, true, "and the send started")
        expectEqual(killed?.settings.minimumDistanceMeters, 42, "the rider's change is stored too")
        expectEqual(answered.value, .nothingToDo, "Upload on a ride being sent: the answer is what happens")

        var restarted = killed ?? StravaRideUploadStoredState()
        restarted.ledger.recoverInterruptedSends(now: world.now)
        expectEqual(restarted.ledger[rideID]?.send?.report?.outcome, .unclear, "a restart reports it as unclear")
        expectEqual(restarted.ledger.work(now: world.now, authorizationID: authA).filter { $0.send == nil }.count, 0,
                    "and asks for no second grant")

        let after = try? store.load()
        expectEqual(after?.ledger[rideID]?.send?.report?.outcome, .unclear, "the pass stored its outcome")
        expectEqual(after?.settings.minimumDistanceMeters, 42, "on top of the rider's change")
        expectEqual(keeper.state, after ?? StravaRideUploadStoredState(), "one record in memory and on disk")
    }

    /// A1: clearing the record and storing a pass's copy are one step each;
    /// a pass running across a clear never brings the old record back.
    static func testA1AClearedRecordIsNotWrittenBack() async {
        let initial = stateWithRide()
        let (keeper, store, folder) = keeperWith(initial)
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = UploadWorld()
        world.onStates(.success(StravaRideStatesAnswer(authorizationID: authA, rides: [])))
        world.onSend(.success(grantAnswer(at: world.now)))
        world.onPost(201, #"{"id":5,"error":null}"#)
        world.onReport(.success(serverAnswer(.beingConfirmed, at: world.now)))
        world.duringPost = { keeper.clear() }
        let blocker = await keeper.runPass(connection: connectedA, look: false, environment: world.environment())
        expectEqual(blocker, nil, "the pass ends")
        let stored = try? store.load()
        expect(stored?.ledger.records.isEmpty == true, "the cleared record stays cleared")
        expect(stored?.recordID != initial.recordID, "a new record file")
        expect(keeper.state.ledger.records.isEmpty, "in memory as well")
        keeper.mutate { $0.settings.minimumDistanceMeters = 7 }
        expectEqual((try? store.load())?.ledger.records.count, 0, "a later change starts from the cleared record")
    }

    /// A2: a report still due survives the phone learning of another
    /// authorization, and goes before the ride states.
    static func testA2AReportOutlivesAnAuthorizationChange() async {
        var state = stateWithRide()
        let taken = UUID()
        state.ledger.note([.init(workoutID: taken, startDate: at(200), endDate: at(300), activeDuration: 90,
                                 distanceMeters: 500)], settings: state.settings, now: at(400))
        state.ledger.startSend(rideID, sendID: sendOne, attempt: 1, externalID: rideExternalID,
                               creator: .appOnly, now: at(500))
        state.ledger.recordOutcome(rideID, StravaRidePendingReport(outcome: .beingConfirmed, uploadID: "5", madeAt: at(500)))
        state.ledger.startSend(taken, sendID: sendTwo, attempt: 1, externalID: rideExternalID,
                               creator: .appOnly, now: at(500))
        state.ledger.recordOutcome(taken, StravaRidePendingReport(outcome: .neverStarted, madeAt: at(500)))
        let connectedB = StravaRideUploadConnection(
            connected: true, authorizationID: authB, mayUpload: true, uploadAvailable: true
        )
        state.reconcile(with: connectedB, now: at(600))
        expectEqual(state.ledger[rideID]?.send?.report?.uploadID, "5", "the report is kept")
        expectEqual(state.ledger[taken]?.send?.report?.outcome, .neverStarted, "each of them")

        // A ride of B, so the pass also asks for states.
        state.ledger.requestByRider(.init(workoutID: UUID(), startDate: at(-900), endDate: at(-800),
                                          activeDuration: 90, distanceMeters: 500), authorizationID: authB, now: at(600))
        let (keeper, _, folder) = keeperWith(state)
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = UploadWorld()
        world.onReport(.success(serverAnswer(.beingConfirmed, at: world.now)))
        world.onReport(.success(serverAnswer(.pending, at: world.now)))
        world.onStates(.success(StravaRideStatesAnswer(authorizationID: authB, rides: [])))
        world.onSend(.failure(.unavailable))
        _ = await keeper.runPass(connection: connectedB, look: false, environment: world.environment())
        expectEqual(Array(world.calls.prefix(3)), ["report", "report", "states"], "reports go first")
        expectEqual(Set(world.reports.map(\.sendId)), [sendOne, sendTwo], "both delivered under B")
        expectEqual(world.reports.first { $0.sendId == sendOne }?.uploadId, "5", "with Strava's number")
        let after = keeper.state
        expect(after.ledger[rideID]?.send == nil && after.ledger[taken]?.send == nil, "the server has them")
        expectEqual(after.ledger[taken]?.state, .heldForRider,
                    "a ride of A that Strava did not take waits for the rider's answer under B")
    }

    /// A3: after A, B and A again, rides held for the rider's answer about B
    /// go on by themselves; under the same authorization there is nothing to ask.
    static func testA3HeldRidesGoOnUnderTheirOwnAuthorization() async {
        var state = stateWithRide()
        let asked = UUID()
        state.ledger.requestByRider(.init(workoutID: asked, startDate: at(-95 * 86_400), endDate: at(-95 * 86_400 + 600),
                                          activeDuration: 600, distanceMeters: 5_000), authorizationID: authA, now: at(700))
        let connectedB = StravaRideUploadConnection(
            connected: true, authorizationID: authB, mayUpload: true, uploadAvailable: true
        )
        state.reconcile(with: connectedB, now: at(800))
        expectEqual(state.ledger.heldRides(currentAuthorizationID: authB).count, 2, "held under B")
        state.reconcile(with: connectedA, now: at(900))
        expectEqual(state.ledger[rideID]?.state, .pending, "back under A: it goes on")
        expectEqual(state.ledger[rideID]?.riderAsked, false, "unasked, as before")
        expectEqual(state.ledger[asked]?.riderAsked, true, "the rider's request still stands")
        expectEqual(state.ledger.heldRides(currentAuthorizationID: authA).count, 0, "nothing to ask")
        expectEqual(Set(state.ledger.work(now: at(900), authorizationID: authA).map(\.workoutID)), [rideID, asked],
                    "both may go")

        // Older than 90 days and unasked: only the rider sends it.
        var old = stateWithRide()
        old.reconcile(with: connectedB, now: at(800))
        old.reconcile(with: connectedA, now: at(95 * 86_400))
        let world = UploadWorld()
        world.now = at(95 * 86_400)
        await StravaRideUploadRunner.run(&old, connection: connectedA, environment: world.environment())
        expectEqual(old.ledger[rideID]?.reason, .waitedLongerThan90Days, "an old unasked ride is not sent by itself")
        expectEqual(world.sendRequests.count, 0, "nor asked for")
    }

    /// A4: the phone's clock says nothing about the token's lifetime.
    static func testA4AGrantIsNotJudgedOnThePhonesClock() {
        for offset in [-6 * 3_600.0, 3_600.0] {
            let received = at(0)
            // The phone runs 6 hours fast, or an hour slow.
            let expires = StravaRideServerAPI.timestamp(received.addingTimeInterval(offset + (offset < 0 ? 3_600 : 0)))
            let json = #"{"answer":"grant","authorizationId":"\#(authA)","sendId":"\#(sendOne)","attempt":1,"#
                + #""externalId":"\#(rideExternalID)","accessToken":"\#(tokenText)","tokenExpiresAt":"\#(expires)"}"#
            let decoded = try? StravaRideServerAnswer.decode(Data(json.utf8), receivedAt: received)
            expectEqual(decoded?.grant?.token?.accessToken, tokenText, "a grant is read whatever the clock says")
        }
        let badToken = #"{"answer":"grant","sendId":"\#(sendOne)","attempt":1,"externalId":"\#(rideExternalID)","#
            + #""accessToken":"has space in it 1234567","tokenExpiresAt":"2026-12-11T15:00:00Z"}"#
        let decoded = try? StravaRideServerAnswer.decode(Data(badToken.utf8), receivedAt: at(0))
        expectEqual(decoded?.grant?.sendID, sendOne, "a grant with an unusable token is still known")
        expect(decoded?.grant != nil && decoded?.grant?.token == nil, "without its token")
    }

    /// A4: a grant the phone does not use goes back as never started.
    static func testA4AGrantThePhoneCannotUseGoesBack() async {
        // Phone clock 6 hours ahead of the token's expiry: the file still goes.
        let fast = UploadWorld()
        var state = stateWithRide()
        var grant = grantAnswer(at: fast.now)
        grant.grant = StravaRideGrant(
            sendID: sendOne, attempt: 1, externalID: rideExternalID,
            token: StravaRideUploadToken.validated(accessToken: tokenText, expiresAt: fast.now.addingTimeInterval(-5 * 3_600))
        )
        fast.onSend(.success(grant))
        fast.onPost(201, #"{"id":5,"error":null}"#)
        fast.onReport(.success(serverAnswer(.beingConfirmed, at: fast.now)))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: fast.environment())
        expectEqual(fast.posts.count, 1, "a fast clock does not hold the file back")
        expectEqual(state.ledger[rideID]?.state, .confirming, "it went")

        // A token the phone cannot use: handed back, not left open.
        let world = UploadWorld()
        var unusable = stateWithRide()
        var bad = grantAnswer(at: world.now)
        bad.grant = StravaRideGrant(sendID: sendOne, attempt: 1, externalID: rideExternalID, token: nil)
        world.onSend(.success(bad))
        world.onReport(.success(serverAnswer(.pending, at: world.now)))
        let blocker = await StravaRideUploadRunner.run(&unusable, connection: connectedA, environment: world.environment())
        expectEqual(blocker, .waiting, "the pass stops")
        expectEqual(world.posts.count, 0, "nothing left")
        expectEqual(world.reports.first?.outcome, "neverStarted", "the grant went back at once")
        expectEqual(world.reports.first?.sendId, sendOne, "this grant")
        expectEqual(unusable.ledger[rideID]?.state, .pending, "the ride is free again")
    }

    /// A5: a report's outcome never gets weaker on the phone; a clock set
    /// back keeps its numbers, and seven days forward keep the one its
    /// outcome stands on.
    static func testA5AClockSetBackKeepsAReportsEvidence() {
        func ledger(_ outcome: StravaRideSendOutcome, upload: String?, activity: String?) -> StravaRideUploadLedger {
            var ledger = ledgerWithOneRide(rideID)
            ledger.startSend(rideID, sendID: sendOne, attempt: 1, externalID: rideExternalID,
                             creator: .appOnly, now: at(10_000))
            ledger.recordOutcome(rideID, StravaRidePendingReport(
                outcome: outcome, uploadID: upload, activityID: activity, madeAt: at(10_000)
            ))
            return ledger
        }
        var back = ledger(.onStrava, upload: "5", activity: "77")
        back.normalize(now: at(10_000 - 3_600))
        let kept = back[rideID]?.send?.report
        expectEqual(kept?.outcome, .onStrava, "a clock set back weakens nothing")
        expectEqual(kept?.uploadID, "5", "and keeps the upload")
        expectEqual(kept?.activityID, "77", "and the activity")

        let week = at(10_000 + 8 * 86_400)
        for (outcome, upload, activity) in [
            (StravaRideSendOutcome.onStrava, nil as String?, "77" as String?),
            (.beingConfirmed, "5", nil),
            (.duplicate, nil, "77"),
            (.unclear, nil, nil),
        ] {
            var late = ledger(outcome, upload: "5", activity: outcome == .onStrava || outcome == .duplicate ? "77" : nil)
            late.normalize(now: week)
            let report = late[rideID]?.send?.report
            expectEqual(report?.outcome, outcome, "\(outcome) stays \(outcome) after seven days")
            expectEqual(report?.uploadID, upload, "\(outcome): the upload")
            expectEqual(report?.activityID, activity, "\(outcome): the activity")
        }
    }

    /// W1: rides the server's time rules refuse are not sent, not asked
    /// about, and one refused ride holds up no other.
    static func testW1RideTimesTheServerRefuses() async {
        var state = stateWithRide()
        let long = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(-8 * 86_400), endDate: at(300),
                                             activeDuration: 8 * 86_400, distanceMeters: 900_000)
        let empty = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(300), endDate: at(300.0004),
                                              activeDuration: 0, distanceMeters: 0)
        let fresh = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(400), endDate: at(600),
                                              activeDuration: 200, distanceMeters: 500)
        let farAhead = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(150), endDate: at(250),
                                                 activeDuration: 100, distanceMeters: 500)
        state.ledger.note([long, empty, fresh, farAhead], settings: state.settings, now: at(700))
        expectEqual(state.ledger[long.workoutID]?.state, .skipped, "a ride longer than seven days")
        expectEqual(state.ledger[long.workoutID]?.reason, .longerThanSevenDays, "says why")
        expectEqual(state.ledger[empty.workoutID]?.reason, .rideTimesInvalid, "an end at its start, to the millisecond")
        expectEqual(state.ledger[long.workoutID]?.row(at: at(700)).actions, [], "and offers no Upload")
        expectEqual(state.ledger.requestByRider(long, authorizationID: authA, now: at(700)), .nothingToDo,
                    "nor goes on the rider's tap")
        let queried = Set(state.ledger.stateQueries(authorizationID: authA, now: at(700)).map(\.workoutID))
        expectEqual(queried, [rideID, farAhead.workoutID], "neither is asked about, nor a ride that just ended")

        // The server refuses any list with this ride (its clock is behind).
        let refused = StravaRideServerAPI.workoutID(farAhead.workoutID)
        let world = UploadWorld()
        world.statesResponder = { body in
            if body.rides.contains(where: { $0.workoutId == refused }) { return .failure(.requestRefused) }
            return .success(StravaRideStatesAnswer(authorizationID: authA, rides: body.rides.map {
                (UUID(uuidString: $0.workoutId)!, serverAnswer(.couldNotConfirm, at: world.now))
            }))
        }
        let blocker = await StravaRideUploadRunner.refreshStates(
            &state, connection: connectedA, look: false, environment: world.environment()
        )
        expectEqual(blocker, nil, "one refused ride does not stop the states")
        expectEqual(state.ledger[rideID]?.state, .couldNotConfirm, "the other ride got its answer")
        expectEqual(state.ledger[farAhead.workoutID]?.statesSkippedUntil, world.now.addingTimeInterval(86_400),
                    "the refused one is left out for a day")
        let asked = world.stateRequests.count
        await StravaRideUploadRunner.refreshStates(&state, connection: connectedA, look: false, environment: world.environment())
        expectEqual(world.stateRequests.count, asked + 1, "the next pass asks once")
        expect(!(world.stateRequests.last?.rides.contains { $0.workoutId == refused } ?? true), "without it")

        // A refused report does not hold up the others either: reports go
        // before states and are never in a list.
        var migrated = stateWithRide()
        migrated.ledger.records[0].startDate = at(200)
        migrated.ledger.normalize(now: at(700))
        expectEqual(migrated.ledger[rideID]?.reason, .rideTimesInvalid, "a stored ride with bad times is set aside")
    }

    /// W2: numeric references with any number of leading zeros.
    static func testW2ReferencesWithLeadingZeros() {
        typealias Text = StravaAnswerText
        expectEqual(Text.htmlUnescaped("&#0000000000100;eleted"), "deleted", "decimal")
        expectEqual(Text.htmlUnescaped("&#x000000000064;&#X0000000000000041"), "dA", "hex")
        expectEqual(Text.htmlUnescaped("&#0000000000000;"), "\u{FFFD}", "all zeros is NUL, replaced")
        expectEqual(Text.htmlUnescaped("&#00000000000001114112;"), "\u{FFFD}", "past the last code point")
        expectEqual(Text.htmlUnescaped("&#0000000000000000000000000000000000000000065"), "A", "any number of zeros")
        expectEqual(StravaRideUploadAPI.classifyPost(httpStatus: 200, body: Data(
            #"{"id":1,"error":null,"status":"The created activity has been &#0000000000100;eleted."}"#.utf8
        )).outcome, .deletedOnStrava, "the deleted wording behind padded references")
    }

    static func testADuplicateOnA2xxCarriesItsUpload() async {
        let world = UploadWorld()
        var state = stateWithRide()
        world.onSend(.success(grantAnswer(at: world.now)))
        world.onPost(200, #"{"id":77,"id_str":"77","error":"x.tcx duplicate of activity 4242","status":"There was an error processing your activity."}"#)
        world.onReport(.success(serverAnswer(.beingConfirmed, at: world.now)))
        await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
        expectEqual(world.reports.first?.outcome, "duplicate", "a duplicate")
        expectEqual(world.reports.first?.activityId, "4242", "with the activity it names")
        expectEqual(world.reports.first?.uploadId, "77", "and the upload, for the server's duplicate rule")
    }

    static func testARideSentWithoutHeartRateSaysSo() async {
        for tookNothing in [false, true] {
            let world = UploadWorld()
            var state = stateWithRide()
            var noHeart = sampleRide()
            noHeart.heartRates = []
            world.health = .success(snapshot(noHeart))
            state.ledger.update(rideID) { $0.heartRateWaitStartedAt = world.now.addingTimeInterval(-31 * 60) }
            world.onSend(.success(grantAnswer(at: world.now)))
            if tookNothing { world.onPost(.notSent) } else { world.onPost(201, #"{"id":5,"error":null}"#) }
            world.onReport(.success(serverAnswer(tookNothing ? .pending : .beingConfirmed, at: world.now)))
            await StravaRideUploadRunner.run(&state, connection: connectedA, environment: world.environment())
            expectEqual(state.ledger[rideID]?.sentWithoutHeartRate, !tookNothing,
                        tookNothing ? "a file that never left went nowhere" : "the ride went without heart rate")
        }
    }

    static func testAnotherActivityWithoutAClaim() {
        var ledger = ledgerWithOneRide(rideID)
        ledger.apply(serverAnswer(.otherActivityOnStrava, at: at(800)), to: rideID, now: at(800), fromStates: true)
        expectEqual(ledger[rideID]?.state, .failed, "no number to link to: Not sent")
        expectEqual(ledger[rideID]?.reason, .otherActivityAtThisTime, "Strava had another activity at this time")
        expectEqual(ledger[rideID]?.row(at: at(800)).actions, [.sendAgain], "with Send again")
    }

    static func testANewAnswerKindLeavesOneRideAlone() {
        let json = #"{"authorizationId":"\#(authA)","rides":[{"workoutId":"0a1b2c3d-0000-4000-8000-00000000abcd","answer":"somethingNew","whatever":[1]},"#
            + #"{"workoutId":"0a1b2c3d-0000-4000-8000-00000000abce","answer":"deletedOnStrava"}]}"#
        let states = try? StravaRideServerAnswer.decodeStates(Data(json.utf8), receivedAt: at(0))
        expectEqual(states?.rides.count, 2, "the list is still read")
        expectEqual(states?.rides.first?.answer.kind, .unrecognized, "the new answer is set aside")
        expectEqual(states?.rides.last?.answer.kind, .deletedOnStrava, "the other ride gets its answer")
        var ledger = ledgerWithOneRide(rideID)
        ledger.update(rideID) { $0.move(to: .confirming, now: at(700)) }
        if let answer = states?.rides.first?.answer {
            ledger.apply(answer, to: rideID, now: at(800), fromStates: true)
        }
        expectEqual(ledger[rideID]?.state, .confirming, "and the ride stays as it was")
        expect((try? StravaRideServerAnswer.decode(Data(#"{"answer":"somethingNew"}"#.utf8), receivedAt: at(0))) == nil,
               "a send request's own answer must still be one the app knows")
    }

    static func testAnUnknownEndingStillEnds() {
        expectEqual(StravaConnectionEndingV1.Reason(serverCode: "revoked"), .revoked, "a known reason")
        expectEqual(StravaConnectionEndingV1.Reason(serverCode: "somethingNew"), .other, "a new one still ends")
        expectEqual(StravaConnectionEndingV1.Reason(serverCode: "other"), .other, "the app's own word is no code")
    }

    // MARK: Pieces

    static func testPiecesOfARide() {
        var record = StravaRideUploadRecord(
            workoutID: rideID, startDate: at(0), endDate: at(120), distanceMeters: 500,
            firstSeenAt: at(200), state: .pending, authorizationID: authA
        )
        let now = at(300)
        func decide(_ snapshot: StravaRideHealthSnapshot, at time: Date = now) -> StravaRidePiecesDecision {
            StravaRidePieces.decide(snapshot, record: record, now: time)
        }
        var noRoute = sampleRide()
        noRoute.locations = []
        expectEqual(decide(snapshot(noRoute, notAsked: true)), .wait(.routePermissionNotAsked, heartRateWaitStartedAt: nil),
                    "the route permission was never asked")
        expectEqual(decide(snapshot(noRoute)), .wait(.routeNotArrived, heartRateWaitStartedAt: nil),
                    "a Watch route not here yet")
        expectEqual(decide(snapshot(noRoute), at: at(200 + 7_200)), .wait(.routeUnreadable, heartRateWaitStartedAt: nil),
                    "two hours later it cannot be read")
        expectEqual(decide(snapshot(noRoute, phone: true)), .wait(.routeUnreadable, heartRateWaitStartedAt: nil),
                    "an iPhone ride wrote its route here: at once")
        for mark in [StravaRideRouteMark.unknown, .notSaid] {
            expectEqual(decide(snapshot(noRoute, mark: mark)), .wait(.routeNotArrived, heartRateWaitStartedAt: nil),
                        "\(mark) waits for a route")
        }
        var partial = sampleRide()
        partial.routeIsComplete = false
        expectEqual(decide(snapshot(partial)), .wait(.routeNotArrived, heartRateWaitStartedAt: nil),
                    "part of a route is not enough")
        expectEqual(decide(snapshot(noRoute, mark: .none)), .send(noRoute, withoutHeartRate: false),
                    "no route recorded: nothing to wait for")
        expectEqual(decide(snapshot()), .send(sampleRide(), withoutHeartRate: false), "everything here")

        var picked = record
        picked.riderAsked = true
        picked.firstSeenAt = at(100_000)
        expectEqual(
            StravaRidePieces.decide(snapshot(noRoute), record: picked, now: at(100_000)),
            .wait(.routeUnreadable, heartRateWaitStartedAt: nil), "a ride picked by hand that ended long ago"
        )
        picked.sendWithoutMap = true
        var withoutMap = partial
        withoutMap.locations = []
        expectEqual(StravaRidePieces.decide(snapshot(partial), record: picked, now: at(100_000)),
                    .send(withoutMap, withoutHeartRate: false),
                    "Send without map leaves out the partial route, and only on the rider's tap")
        expectEqual(StravaRidePieces.decide(snapshot(), record: picked, now: at(100_000)),
                    .send(noRoute, withoutHeartRate: false), "a late route is still excluded after Send without map")

        // Heart rate.
        var lateHeart = sampleRide()
        lateHeart.heartRates = lateHeart.heartRates.filter { $0.time < at(50) }
        expectEqual(decide(snapshot(lateHeart)), .wait(.heartRateNotArrived, heartRateWaitStartedAt: now),
                    "samples short of the end are waited for")
        record.heartRateWaitStartedAt = now
        expectEqual(decide(snapshot(lateHeart), at: now.addingTimeInterval(29 * 60)),
                    .wait(.heartRateNotArrived, heartRateWaitStartedAt: now), "for up to 30 minutes")
        expectEqual(decide(snapshot(lateHeart), at: now.addingTimeInterval(30 * 60)),
                    .send(lateHeart, withoutHeartRate: false), "then the ride goes with what is there")
        record.heartRateWaitStartedAt = nil
        expectEqual(decide(snapshot(lateHeart, heartRate: false)), .send(lateHeart, withoutHeartRate: false),
                    "a ride whose statistics show no heart rate does not wait for it")
        var pausedEnd = lateHeart
        pausedEnd.pauses = [DateInterval(start: at(55), end: at(120))]
        expectEqual(StravaRidePieces.lastRidingMoment(of: pausedEnd), at(55), "a pause to the end")
        expectEqual(decide(snapshot(pausedEnd)), .send(pausedEnd, withoutHeartRate: false),
                    "a gap in a final pause is no missing sample")
        var noHeart = sampleRide()
        noHeart.heartRates = []
        expectEqual(decide(snapshot(noHeart)), .wait(.heartRateNotArrived, heartRateWaitStartedAt: now),
                    "a ride with a route and no samples waits 30 minutes")
        record.heartRateWaitStartedAt = now.addingTimeInterval(-31 * 60)
        expectEqual(decide(snapshot(noHeart)), .send(noHeart, withoutHeartRate: true),
                    "then goes without heart rate, and says so")
        expectEqual(decide(snapshot(noHeart, heartRate: false)), .send(noHeart, withoutHeartRate: false),
                    "no heart rate promised: nothing missing")
        record.heartRateWaitStartedAt = now.addingTimeInterval(86_400)
        expectEqual(decide(snapshot(lateHeart)), .wait(.heartRateNotArrived, heartRateWaitStartedAt: now),
                    "a wait that began in the future starts again")
        record.heartRateWaitStartedAt = nil

        var bare = noRoute
        bare.heartRates = []
        expectEqual(decide(snapshot(bare, mark: .none)), .wait(.heartRateNotArrived, heartRateWaitStartedAt: nil),
                    "without a route heart rate is needed")
        expectEqual(decide(snapshot(bare, mark: .none), at: at(200 + 7_200)),
                    .wait(.heartRateUnreadable, heartRateWaitStartedAt: nil), "after two hours it cannot be read")
        expectEqual(decide(snapshot(bare, mark: .none, heartRate: false)), .fail(.nothingToSend),
                    "a ride with neither is not sent")
    }

    // MARK: The record

    static func testReasonsAndWaits() {
        var record = StravaRideUploadRecord(
            workoutID: rideID, startDate: at(0), endDate: at(120), distanceMeters: nil,
            firstSeenAt: at(200), state: .pending, authorizationID: authA
        )
        record.move(to: .waitingForPiece, reason: .routeNotArrived, now: at(300))
        record.move(to: .pending, now: at(400))
        expect(record.reason == nil, "a reason never outlives its state (S26)")
        record.move(to: .failed, reason: .fileNotAccepted, now: at(500))
        record.move(to: .couldNotConfirm, now: at(600))
        expect(record.reason == nil, "nor across finished states")
        record.wait(until: at(600 + 10 * 86_400), now: at(600))
        expectEqual(record.nextAttemptAt, at(600 + 86_400), "no wait more than a day ahead (S22)")

        var ledger = StravaRideUploadLedger()
        var stored = record
        stored.state = .pending
        stored.nextAttemptAt = at(30 * 86_400)
        ledger.records = [stored]
        ledger.normalize(now: at(1_000))
        expectEqual(ledger[rideID]?.nextAttemptAt, at(1_000 + 86_400), "a wait stored with a wrong clock is cut on read")
        let decoded = StravaRideUploadStore.decode(try! StravaRideUploadStore.encoder.encode(
            StravaRideUploadStoredState(ledger: ledger)
        ))
        expect((decoded.ledger[rideID]?.nextAttemptAt ?? .distantFuture) <= Date().addingTimeInterval(86_400 + 5),
               "and when the store reads it")
        expectEqual(StravaRideUploadReason(serverReason: "fileNotAccepted"), .fileNotAccepted, "server codes")
        expectEqual(StravaRideUploadReason(serverReason: "somethingNew"), .notSentOther, "an unknown code")
    }

    static func testClaimsHold24HoursOnThePhonesClock() {
        let received = at(10_000)
        let claim = StravaRideClaim(activityID: "5", confirmedAt: received.addingTimeInterval(-3_600), receivedAt: received)
        expect(claim.isValid(at: received), "at receipt")
        expect(claim.isValid(at: received.addingTimeInterval(22 * 3_600)), "within 24 hours of Strava's confirmation")
        expect(!claim.isValid(at: received.addingTimeInterval(23 * 3_600)), "not after")
        expect(!claim.isValid(at: received.addingTimeInterval(-1)), "a clock set back counts as outside")
        var record = StravaRideUploadRecord(
            workoutID: rideID, startDate: at(0), endDate: at(120), distanceMeters: nil,
            firstSeenAt: at(200), state: .done, authorizationID: authA
        )
        record.claim = claim
        var ledger = StravaRideUploadLedger(records: [record])
        expectEqual(ledger.records[0].row(at: received).activityID, "5", "the link")
        // A clock set back hides the link at once, and once out the claim
        // stays out even when the clock is right again.
        expectEqual(ledger.records[0].row(at: received.addingTimeInterval(-60)).activityID, nil, "hidden")
        ledger.normalize(now: received.addingTimeInterval(-60))
        expectEqual(ledger[rideID]?.claim, nil, "and dropped")
        expectEqual(ledger[rideID]?.row(at: received).activityID, nil, "until the server confirms it again")
        expectEqual(ledger[rideID]?.row(at: received).actions, [], "Uploaded: no send")
        expectEqual(ledger[rideID]?.state, .done, "still uploaded")
    }

    static func testRidesAreBoundToTheirAuthorization() {
        let now = at(10_000)
        var state = stateWithRide()
        let confirming = UUID(), done = UUID(), sendingOwn = UUID()
        for (index, id) in [confirming, done, sendingOwn].enumerated() {
            state.ledger.note([.init(workoutID: id, startDate: at(Double(index) * 1_000 + 200),
                                     endDate: at(Double(index) * 1_000 + 300), activeDuration: 90, distanceMeters: 500)],
                              settings: state.settings, now: at(5_000))
        }
        state.ledger.update(confirming) { $0.move(to: .confirming, now: now) }
        state.ledger.update(done) {
            $0.move(to: .done, now: now)
            $0.claim = StravaRideClaim(activityID: "9", confirmedAt: now, receivedAt: now)
        }
        state.ledger.startSend(sendingOwn, sendID: sendOne, attempt: 1, externalID: rideExternalID,
                               creator: .appOnly, now: now)
        state.reconcile(with: StravaRideUploadConnection(
            connected: true, authorizationID: authB, mayUpload: true, uploadAvailable: true
        ), now: now)
        expectEqual(state.ledger[rideID]?.state, .heldForRider, "a waiting ride is held")
        expectEqual(state.ledger[rideID]?.row(at: now).actions, [.chooseAccount], "for the rider's answer")
        expectEqual(state.ledger[confirming]?.state, .couldNotConfirm, "a ride being confirmed can no longer be")
        expectEqual(state.ledger[done]?.state, .done, "a ride on Strava stays uploaded")
        expectEqual(state.ledger[done]?.claim, nil, "without its link")
        expectEqual(state.ledger[sendingOwn]?.state, .sending, "a send of its own keeps its report")
        expectEqual(state.ledger[sendingOwn]?.send?.sendID, sendOne, "for the server to settle (A2)")
        expect(!state.settings.automatic, "the switch goes off under another authorization")
        expectEqual(state.ledger.work(now: now, authorizationID: authB).count, 0, "nothing goes by itself")

        let candidate = StravaRideUploadCandidate(workoutID: rideID, startDate: at(0), endDate: at(120),
                                                  activeDuration: 90, distanceMeters: 500)
        expectEqual(state.ledger.requestByRider(candidate, authorizationID: authB, now: now), .needsAccountChoice,
                    "Upload on a ride of another account asks first")
        var declined = state
        declined.ledger.answerHeldRides(send: false, authorizationID: authB, now: now)
        expectEqual(declined.ledger[rideID]?.state, .failed, "Don't send")
        expectEqual(declined.ledger[rideID]?.reason, .riderDeclinedAccount, "leaves it not sent")
        state.ledger.answerHeldRides(send: true, authorizationID: authB, now: now)
        expectEqual(state.ledger[rideID]?.authorizationID, authB, "Send binds it to the account connected now")
        expectEqual(state.ledger[rideID]?.riderChoseAccount, true, "and says so")
        expectEqual(state.ledger.work(now: now, authorizationID: authB).map(\.workoutID), [rideID], "it may go")

        var ended = stateWithRide()
        ended.ledger.update(rideID) {
            $0.move(to: .done, now: now)
            $0.claim = StravaRideClaim(activityID: "9", confirmedAt: now, receivedAt: now)
        }
        ended.reconcile(with: .notConnected, now: now)
        expectEqual(ended.ledger[rideID]?.claim, nil, "a connection that ended drops Strava's numbers")
        expect(!ended.settings.automatic && ended.settings.turnedOffByItself, "and turns the switch off")

        var waiting = stateWithRide()
        waiting.ledger.update(rideID) {
            $0.move(to: .waitingForPermission, now: now)
            $0.wait(until: now.addingTimeInterval(3_600), now: now)
        }
        waiting.reconcile(with: connectedA, now: now)
        expectEqual(waiting.ledger[rideID]?.nextAttemptAt, nil, "the permission is back: the ride goes on")
        expect(waiting.settings.automatic, "and the switch stays on")
    }

    static func testTheSwitchFollowsTheConnection() {
        var state = StravaRideUploadStoredState()
        var connection = connectedA
        connection.mayUpload = false
        expect(connection.switchNeedsSignIn, "without grants the switch opens a sign-in")
        expect(!state.turnUploadOn(connection: connection, now: at(0)), "and does not turn on")
        expect(!state.turnUploadOn(connection: .notConnected, now: at(0)), "nor without a connection")
        expect(!connectedA.switchNeedsSignIn, "with the permission and a confirmed sign-in it needs none")
        expect(state.turnUploadOn(connection: connectedA, now: at(0)), "it turns on")
        expectEqual(state.settings.enabledAuthorizationID, authA, "under this authorization")
        expectEqual(state.settings.enabledSince, at(0), "from now")
        var paused = connectedA
        paused.uploadAvailable = false
        var other = StravaRideUploadStoredState()
        expect(!other.turnUploadOn(connection: paused, now: at(0)), "not while upload is paused")
        state.reconcile(with: StravaRideUploadConnection(
            connected: true, authorizationID: authA, mayUpload: false, uploadAvailable: true
        ), now: at(10))
        expect(state.settings.automatic, "a lost permission leaves the switch on")
        state.settings.turnOff()
        expect(!state.settings.automatic && !state.settings.turnedOffByItself, "the rider turns it off")
    }

    static func testRiderActionsAndRows() {
        let now = at(1_000)
        var state = stateWithRide()
        let candidate = StravaRideUploadCandidate(workoutID: rideID, startDate: at(0), endDate: at(120),
                                                  activeDuration: 90, distanceMeters: 500)
        state.ledger.update(rideID) { $0.move(to: .waitingForPiece, reason: .routeUnreadable, now: now) }
        expectEqual(state.ledger[rideID]?.row(at: now).actions, [.checkHealthAccess, .sendWithoutMap],
                    "Check Health access and Send without map")
        expectEqual(state.ledger.requestByRider(candidate, authorizationID: authA, withoutMap: true, now: now), .queued,
                    "Send without map")
        expectEqual(state.ledger[rideID]?.sendWithoutMap, true, "remembered for the send")
        expectEqual(state.ledger[rideID]?.riderAsked, true, "as the rider's request")
        state.ledger.update(rideID) { $0.move(to: .deletedOnStrava, now: now) }
        expectEqual(state.ledger[rideID]?.sendWithoutMap, false, "a settled ride forgets the request")
        expectEqual(state.ledger[rideID]?.row(at: now).actions, [.sendAgain], "Deleted on Strava: Send again")
        state.ledger.update(rideID) { $0.move(to: .done, now: now) }
        expectEqual(state.ledger.requestByRider(candidate, authorizationID: authA, now: now), .nothingToDo,
                    "an uploaded ride is not sent again")
        let unknown = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(-9_000), endDate: at(-8_000),
                                                activeDuration: 900, distanceMeters: 5_000)
        expectEqual(state.ledger.requestByRider(unknown, authorizationID: authA, now: now), .queued,
                    "a ride not in the record goes on Upload")
        expectEqual(state.ledger[unknown.workoutID]?.riderAsked, true, "asked by the rider")
        let cases: [(StravaRideUploadState, StravaRideUploadReason?, [StravaRideUploadAction])] = [
            (.skipped, .belowMinimumDistance, [.upload]),
            (.failed, .nothingToSend, []),
            (.failed, .fileNotAccepted, [.sendAgain]),
            (.waitingForPiece, .routePermissionNotAsked, [.allowRouteAccess, .sendWithoutMap]),
            (.waitingForPiece, .heartRateUnreadable, [.checkHealthAccess]),
            (.sending, .sendingFromAnotherPhone, []),
        ]
        for (stateValue, reason, actions) in cases {
            var record = state.ledger[rideID]!
            record.move(to: stateValue, reason: reason, now: now)
            expectEqual(record.row(at: now).actions, actions, "\(stateValue) \(String(describing: reason))")
        }
    }

    static func testLedgerOnlyTakesRidesAfterTheSwitchWasTurnedOn() {
        var ledger = StravaRideUploadLedger()
        var settings = StravaRideUploadSettings()
        let before = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(0), endDate: at(100),
                                               activeDuration: 90, distanceMeters: 500)
        let after = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(300), endDate: at(400),
                                              activeDuration: 90, distanceMeters: 500)
        expect(!ledger.note([before, after], settings: settings, now: at(500)), "nothing while upload is off")
        settings.turnOn(authorizationID: authA, now: at(200))
        expect(ledger.note([before, after], settings: settings, now: at(500)), "a ride after the switch")
        expectEqual(ledger.records.map(\.workoutID), [after.workoutID], "only rides that end after it")
        expectEqual(ledger.records.first?.authorizationID, authA, "bound to the authorization")
        settings.minimumDistanceMeters = 1_000
        let short = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(600), endDate: at(700),
                                              activeDuration: 90, distanceMeters: 500)
        ledger.note([short], settings: settings, now: at(800))
        expectEqual(ledger[short.workoutID]?.state, .skipped, "below the minimum distance")
        expectEqual(ledger[short.workoutID]?.reason, .belowMinimumDistance, "says why")
        settings.minimumDistanceMeters = 0
        settings.minimumDurationSeconds = 600
        let brief = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(900), endDate: at(1_000),
                                              activeDuration: 90, distanceMeters: 500)
        ledger.note([brief], settings: settings, now: at(1_100))
        expectEqual(ledger[brief.workoutID]?.reason, .belowMinimumDuration, "below the minimum duration")
        settings.turnOff()
        let later = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(1_200), endDate: at(1_300),
                                              activeDuration: 900, distanceMeters: 5_000)
        expect(!ledger.note([later], settings: settings, now: at(1_400)), "the switch off takes nothing")
    }

    static func testEarlyEmptyRideRecheckedOnce() {
        let candidate = StravaRideUploadCandidate(workoutID: rideID, startDate: at(0), endDate: at(120),
                                                  activeDuration: 120, distanceMeters: 80)
        var settings = StravaRideUploadSettings()
        settings.turnOn(authorizationID: authA, now: at(-1))
        var ledger = StravaRideUploadLedger()
        ledger.note([candidate], settings: settings, now: at(121))
        ledger.update(rideID) { $0.move(to: .failed, reason: .nothingToSend, now: at(123)) }
        func rechecks(_ source: StravaRideUploadLedger, at time: Date = at(300)) -> Bool {
            var copy = source
            return copy.note([candidate], settings: settings, now: time)
        }
        expect(!rechecks(ledger, at: at(140)), "no immediate loop on an empty export")
        expect(!rechecks(ledger, at: at(2000)), "no old failures")
        var attempted = ledger
        attempted.update(rideID) { $0.earlierSendStarted = true }
        expect(!rechecks(attempted), "never retry an attempted post")
        var other = ledger
        other.update(rideID) { $0.authorizationID = authB }
        expect(!rechecks(other), "never rebind to another athlete")
        settings.minimumDistanceMeters = 500
        expect(!rechecks(ledger), "honor current minimums")
        settings.minimumDistanceMeters = 0
        expect(ledger.note([candidate], settings: settings, now: at(300)), "one fresh read after sync")
        expectEqual(ledger[rideID]?.state, .pending, "queued for a new Health read")
        expectEqual(ledger[rideID]?.riderAsked, false, "still automatic")
        ledger.update(rideID) { $0.move(to: .failed, reason: .nothingToSend, now: at(302)) }
        expect(!rechecks(ledger, at: at(400)), "a second empty export stays failed")
    }

    static func testRetentionAndForgottenRides() {
        var ledger = StravaRideUploadLedger()
        var settings = StravaRideUploadSettings()
        settings.turnOn(authorizationID: authA, now: at(0))
        let first = StravaRideUploadCandidate(workoutID: UUID(), startDate: at(100), endDate: at(200),
                                              activeDuration: 90, distanceMeters: 500)
        ledger.note([first], settings: settings, now: at(300))
        ledger.update(first.workoutID) { $0.move(to: .done, now: at(300)) }
        ledger.normalize(now: at(300 + 179 * 86_400))
        expect(ledger[first.workoutID] != nil, "kept for 180 days")
        ledger.normalize(now: at(300 + 181 * 86_400))
        expect(ledger[first.workoutID] == nil, "and then forgotten")
        expect(ledger.endedInForgottenTime(at(200.5)), "with a second of margin")
        expect(!ledger.note([first], settings: settings, now: at(400 + 181 * 86_400)), "never taken again")

        var full = StravaRideUploadLedger()
        for index in 0..<205 {
            var record = StravaRideUploadRecord(
                workoutID: UUID(), startDate: at(Double(index) * 1_000), endDate: at(Double(index) * 1_000 + 500),
                distanceMeters: nil, firstSeenAt: at(0), state: index == 0 ? .pending : .done, authorizationID: authA
            )
            record.stateChangedAt = at(300_000)
            full.records.append(record)
        }
        full.normalize(now: at(300_000))
        expectEqual(full.records.count, 200, "at most 200")
        expectEqual(full.records.first?.state, .pending, "open rides are kept")
        expectEqual(full.forgottenThrough, at(5_500), "the newest forgotten ride is remembered")
    }

    static func testStoreCarriesOverTheOldFormatWithoutItsText() {
        let old = #"""
        {"connections":{"spans":[]},"ledger":{"forgottenThrough":1797000000000,"records":[
        {"attempts":2,"detail":"Strava said: Bad file &lt;x&gt;","distanceMeters":500,"endDate":1797000120000,
         "startDate":1797000000000,"state":"failed","updatedAt":1797000200000,
         "workoutID":"0A1B2C3D-0000-4000-8000-00000000ABCD"},
        {"detail":"Your activity is still being processed.","endDate":1797001120000,"startDate":1797001000000,
         "state":"accepted","updatedAt":1797001200000,"uploadID":16486788,"workoutID":"0A1B2C3D-0000-4000-8000-00000000ABCE"},
        {"endDate":1797002120000,"startDate":1797002000000,"state":"waitingForRoute","updatedAt":1797002200000,
         "workoutID":"0A1B2C3D-0000-4000-8000-00000000ABCF"},
        {"activityID":77,"creator":"Bicino One","endDate":1797003120000,"startDate":1797003000000,"state":"done",
         "updatedAt":1797003200000,"workoutID":"0A1B2C3D-0000-4000-8000-00000000ABD0"}],"schemaVersion":1},
        "settings":{"automatic":true,"enabledSince":1796000000000,"minimumDistanceMeters":1000,"minimumDurationSeconds":60}}
        """#
        let state = StravaRideUploadStore.decode(Data(old.utf8))
        expectEqual(state.schemaVersion, 2, "the new format")
        expectEqual(state.ledger.records.count, 4, "every ride carried over")
        expect(!state.settings.automatic, "the switch is off: the old record knew no authorization")
        expectEqual(state.settings.minimumDistanceMeters, 1_000, "the minimums stay")
        expectEqual(state.ledger.records.map(\.state), [.failed, .couldNotConfirm, .heldForRider, .done], "states")
        expectEqual(state.ledger.records[0].reason, .notSentOther, "a code instead of the text")
        expectEqual(state.ledger.records[1].earlierSendStarted, true, "a ride that may have left")
        expectEqual(state.ledger.records[3].creator, .bicinoOne, "the device label used")
        expectEqual(state.ledger.records[3].claim, nil, "no activity number")
        expectEqual(state.ledger.forgottenThrough, Date(timeIntervalSince1970: 1_797_000_000), "forgotten rides stay so")
        let json = String(decoding: try! StravaRideUploadStore.encoder.encode(state), as: UTF8.self)
        for gone in ["Strava said", "still being processed", "detail", "16486788", "attempts"] {
            expect(!json.contains(gone), "\(gone) is not kept")
        }
        let unknown = StravaRideUploadStore.decode(Data(#"{"schemaVersion":7}"#.utf8))
        expectEqual(unknown.ledger.records.count, 0, "an unknown format starts fresh")
        expect(!unknown.settings.automatic, "with upload off")
        expectEqual(StravaRideUploadStore.decode(Data("garbage".utf8)).ledger.records.count, 0, "so does garbage")
    }

    static func testStoreKeepsItsOwnRecordID() {
        let first = StravaRideUploadStoredState(), second = StravaRideUploadStoredState()
        expect(first.recordID != second.recordID, "every new record has its own ID")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("strava-ride-upload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StravaRideUploadStore(fileURL: directory.appendingPathComponent("state.json"))
        expectEqual((try? store.load())?.ledger.records.count, 0, "no file: a fresh record")
        var state = stateWithRide()
        state.lastAuthorizationID = authA
        do {
            try store.save(state)
            let loaded = try store.load()
            expectEqual(loaded.recordID, state.recordID, "the ID stays with the file")
            expectEqual(loaded.ledger.records.count, 1, "and its rides")
            expectEqual(loaded.lastAuthorizationID, authA, "and the authorization it last knew")
            let excluded = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            expectEqual(excluded, true, "left out of backups")
            try store.erase()
            let fresh = try store.load()
            expect(fresh.recordID != state.recordID, "a cleared record starts with a new ID")
        } catch {
            expect(false, "the store works: \(error)")
        }
    }

    static func testRouteMarkWords() {
        expectEqual(StravaRideRouteMark(metadataValue: "saved"), .saved, "saved")
        expectEqual(StravaRideRouteMark(metadataValue: "none"), .none, "none")
        expectEqual(StravaRideRouteMark(metadataValue: "unknown"), .unknown, "unknown")
        expectEqual(StravaRideRouteMark(metadataValue: nil), .notSaid, "an older app says nothing")
        expectEqual(StravaRideRouteMark(metadataValue: "notSaid"), .notSaid, "nor does a stray word")
        expectEqual(StravaRideRouteMark(metadataValue: 1), .notSaid, "nor a number")
        expect(!StravaRideRouteMark.none.expectsRoute && StravaRideRouteMark.notSaid.expectsRoute, "what to wait for")
    }

    static func testUploadRequestAndBody() {
        let request = StravaRideUploadAPI.uploadRequest(accessToken: "token", boundary: "b")
        expectEqual(request.url?.absoluteString, "https://www.strava.com/api/v3/uploads", "Strava's upload address")
        expectEqual(request.httpMethod, "POST", "POST")
        expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token", "the rider's token")
        expectEqual(request.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=b", "multipart")

        let body = StravaRideUploadAPI.uploadBody(
            compressedFile: Data([0x1F, 0x8B, 0xFF, 0x00]), externalID: rideExternalID, format: .tcx, boundary: "b"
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
    }


    // MARK: Transport and the file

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

        let send = Transport.post(using: Transport.makeSession())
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

    static func testPausesFromWorkoutEvents() {
        typealias Ride = StravaRideUploadRide
        #if canImport(HealthKit)
        if #available(macOS 13, *) {
            var ride = sampleRide()
            ride.pauses = Ride.workoutPauses(from: [(at(0), .motionPaused)], end: ride.endDate)
            expectEqual(StravaRideFileWriter.segments(for: ride).first?.count, ride.locations.count,
                        "a stationary Watch ride keeps all its points")
            ride.pauses = Ride.workoutPauses(from: [
                (at(0), .motionPaused), (at(40), .pause), (at(50), .motionResumed), (at(70), .resume)
            ], end: ride.endDate)
            expectEqual(ride.pauses, sampleRide().pauses, "only actual workout transitions cut the track")
        }
        #endif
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

        other.noteConnected(firmwareTarget: "WAVESHARE_AMOLED_206", at: at(36 * 24 * 3_600))
        expectEqual(other.spans.count, 1, "old connections are forgotten")
    }
}
