import Foundation
import HealthKit

@MainActor private var failures = 0

@MainActor
private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

@MainActor
private func expectEqual<T: Equatable>(
    _ actual: T, _ expected: T, _ message: String, line: UInt = #line
) {
    if actual != expected {
        failures += 1
        print("FAIL line \(line): \(message): got \(actual), expected \(expected)")
    }
}

private final class UploadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    func increment() { lock.lock(); _count += 1; lock.unlock() }
}

private let fixedNow = Date(timeIntervalSince1970: 1_797_000_700)
private let rideStart = Date(timeIntervalSince1970: 1_797_000_000)
private let authA = "auth_" + String(repeating: "a", count: 32)
private let authB = "auth_" + String(repeating: "b", count: 32)
private let sampleRecordID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
private let sampleAccessToken = "strava_access_token_1234567890"

private func sampleRide(workoutID: UUID) -> StravaRideUploadRide {
    var ride = StravaRideUploadRide(
        workoutID: workoutID,
        startDate: rideStart,
        endDate: rideStart.addingTimeInterval(120),
        activeDuration: 90,
        distanceMeters: 500,
        activeKilocalories: 12.4
    )
    ride.locations = (0...120).map {
        .init(
            time: rideStart.addingTimeInterval(Double($0)),
            latitude: 1.3 + Double($0) * 1e-5,
            longitude: 103.8,
            altitudeMeters: 10
        )
    }
    return ride
}

private func httpResponse(
    for request: URLRequest,
    status: Int,
    body: String,
    headers: [String: String] = [:]
) -> (Data, URLResponse) {
    var allHeaders = [
        "Content-Type": "application/json",
        "Cache-Control": "private, no-store",
    ]
    for (key, value) in headers {
        allHeaders[key] = value
    }
    let response = HTTPURLResponse(
        url: request.url!,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: allHeaders
    )!
    return (Data(body.utf8), response)
}

@MainActor
private func withClient(
    execute: @escaping StravaHTTPRequestExecutor,
    body: @MainActor (StravaIntegrationClient) async throws -> Void
) async {
    let suite = "StravaRideUploadClientTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    do {
        let credential = OfflineMapInstallationCredential(
            clientInstallationId: "inst_v2_" + String(repeating: "a", count: 32),
            clientInstallationToken: "v1." + String(repeating: "D", count: 43)
        )
        try OfflineMapInstallationCredentialStore(defaults: defaults).save(
            credential,
            serverURLString: OfflineMapServiceConfig.productionServerURLString
        )
        let session = BicinoServiceSession(defaults: defaults)
        let client = StravaIntegrationClient(
            serviceSession: session,
            expectedCallbackScheme: "bikecomputer",
            execute: execute,
            now: { fixedNow }
        )
        try await body(client)
    } catch {
        expect(false, "unexpected test harness error: \(error)")
    }
}

@main
struct StravaRideUploadClientTests {
    @MainActor static func main() async {
        let workout = UUID()
        let id = UUID()
        let send = "send_" + String(repeating: "s", count: 32)
        let request = StravaRideSendRequestBody(
            workoutId: workout.uuidString.lowercased(), startedAt: StravaRideServerAPI.timestamp(rideStart),
            endedAt: StravaRideServerAPI.timestamp(fixedNow), authorizationId: authA,
            recordId: sampleRecordID.uuidString, earlierSendStarted: false,
            riderAsked: true, riderChoseAccount: false, requestId: id
        )
        for (auth, echoed, accepted) in [(authA, id, true), (authB, id, false), (authA, UUID(), false)] {
            await withClient { req in
                guard req.url?.path == StravaRideServerAPI.sendRequestsPath,
                      req.httpBody == StravaRideServerAPI.encode(request) else { throw URLError(.badURL) }
                return httpResponse(for: req, status: 200, body: """
                {"answer":"grant","authorizationId":"\(auth)","requestId":"\(echoed.uuidString.lowercased())",
                "sendId":"\(send)","attempt":1,"externalId":"bicino-\(workout.uuidString.lowercased())",
                "accessToken":"\(sampleAccessToken)","tokenExpiresAt":"2026-12-11T15:00:00Z"}
                """)
            } body: { client in
                let grant = try? await client.requestRideSend(request)
                expectEqual(grant?.grant?.token?.accessToken, accepted ? sampleAccessToken : nil,
                            "Grant must match both request and authorization")
            }
        }
        let report = StravaRideReportBody(sendId: send, recordId: request.recordId, outcome: "unclear",
                                          uploadId: nil, activityId: nil, limitWindow: nil)
        for (status, code, error) in [
            (404, "strava_send_unknown", StravaRideServerError.sendUnknown),
            (404, "other_error", .unavailable), (500, "strava_send_unknown", .unavailable),
            (403, "strava_activity_upload_unavailable", .uploadPaused),
            (422, "strava_ride_request_invalid", .requestRefused)
        ] {
            await withClient { req in
                httpResponse(for: req, status: status, body: #"{"code":"\#(code)","message":"error"}"#)
            } body: { client in
                do { _ = try await client.reportRideSend(report); expect(false, "unexpected report success") }
                catch let actual as StravaRideServerError { expectEqual(actual, error, "Report classification \(code)") }
            }
        }
        for (echo, name, expected) in [(authA, "  River Rider  ", "River Rider"), (authB, "Other", nil),
                                      (authA, "   ", nil), (authA, "A\\nB", nil)] {
            await withClient { req in
                guard req.url?.path == "/v1/integrations/strava/profile",
                      req.url?.query?.contains("authorizationId=" + authA) == true
                else { throw URLError(.badURL) }
                return httpResponse(for: req, status: 200, body: """
                {"authorizationId":"\(echo)","displayName":"\(name)"}
                """)
            } body: { client in
                let received = try await client.athleteDisplayName(authorizationID: authA)
                expectEqual(received, expected, "Only display the confirmed account's name")
            }
        }
        for confirmed in [false, true] {
            await withClient { req in
                httpResponse(for: req, status: 200, body: """
                {"enabled":true,"connected":true,"connectedAt":"2026-12-01T10:00:00Z",
                 "grantedScopes":["read"],"canReadPrivateRoutes":false,"activityUploadAvailable":true,
                 "canUploadActivities":false,"authorization":{"id":"\(authA)","signInConfirmed":\(confirmed),
                 "grantedScopes":["read","activity:write"],"otherPhones":0}}
                """)
            } body: { client in
                let status = try await client.connectionStatus()
                expectEqual(status.authorizationID, authA, "Disconnect retains original identity")
                expectEqual(status.uploadAuthorizationID, confirmed ? authA : nil, "Upload requires confirmed sign-in")
            }
        }
        let posts = UploadCounter()
        let reports = UploadCounter()
        await withClient { req in
            if req.url?.path == StravaRideServerAPI.reportsPath {
                reports.increment()
                if reports.count == 1 { throw URLError(.timedOut) }
                return httpResponse(for: req, status: 200, body: #"{"answer":"beingConfirmed"}"#)
            }
            let json = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
            return httpResponse(for: req, status: 200, body: """
            {"answer":"grant","authorizationId":"\(authA)","requestId":"\(json["requestId"]!)",
            "sendId":"\(send)","attempt":1,"externalId":"bicino-\(workout.uuidString.lowercased())",
            "accessToken":"\(sampleAccessToken)","tokenExpiresAt":"2026-12-11T15:00:00Z"}
            """)
        } body: { client in
            let env = StravaRideUploadEnvironment(
                now: { fixedNow },
                snapshot: { .init(ride: sampleRide(workoutID: $0), routeMark: .saved,
                                  heartRateExpected: false, recordedOnPhone: true, routePermissionNotAsked: false) },
                requestSend: { try await client.requestRideSend($0) },
                report: { try await client.reportRideSend($0) },
                rideStates: { _ in throw StravaRideServerError.unavailable },
                post: { _, _ in
                    posts.increment()
                    return .init(status: 201, body: Data(#"{"id":123,"error":null}"#.utf8))
                }, save: { _ in true }
            )
            var state = StravaRideUploadStoredState()
            let connection = StravaRideUploadConnection(connected: true, authorizationID: authA, mayUpload: true, uploadAvailable: true)
            _ = state.ledger.requestByRider(.init(workoutID: workout, startDate: rideStart,
                endDate: rideStart.addingTimeInterval(120), activeDuration: 90, distanceMeters: 500),
                authorizationID: authA, now: fixedNow)
            for _ in 1...2 {
                await StravaRideUploadRunner.run(&state, connection: connection, environment: env)
            }
            expectEqual(posts.count, 1, "Report retry never reposts the ride")
            expectEqual(reports.count, 2, "Only the report is retried")
            expectEqual(state.ledger[workout]?.state, .confirming, "Server confirms the receipt")
        }
        #if DEBUG
        expect(StravaOAuthPurposeV1.uploadsEnabled, "Dev tests exercise ride delivery")
        await testAShortWakeDeliversReportsAndStates()
        await testADismissedEndingStaysAway()
        await testScreensFollowWhatTheSenderReads()
        await testALeftConnectionIsReadAgainAtOnce()
        await testAnAnswerForAnotherAccountQueuesNothing()
        #else
        expect(!StravaOAuthPurposeV1.uploadsEnabled, "Release is route-only")
        let idleServer = ScriptedServer()
        idleServer.connection = connectionJSON(authA)
        await withService(idleServer, seed: { queue(waitingRide, in: &$0) }) { service, _ in
            let ride = candidate(sentRide)
            expect(!service.setAutomatic(true), "No automatic enrollment")
            expectEqual(service.requestSend(ride, confirmed: question(ride)), .uploadPaused, "No manual send")
            let blocker = await service.runPass(look: true)
            expectEqual(blocker, .uploadPaused, "No background work")
            expect(idleServer.paths.isEmpty, "A waiting ride cannot contact the server")
            expect(service.state.ledger[sentRide] == nil, "No new ride queued")
            expectEqual(service.state.ledger[waitingRide]?.state, .pending, "Existing work is preserved")
        }
        #endif
        if failures > 0 { exit(1) }
        print("Strava ride upload client tests passed")
    }

    // MARK: The service, with the server's answers scripted

    /// G2: with no time for a file, a wake still reports and asks for states.
    /// (Without Health here the pass never gets to the file itself; the
    /// ledger tests cover that it waits.)
    @MainActor private static func testAShortWakeDeliversReportsAndStates() async {
        let server = ScriptedServer()
        server.connection = connectionJSON(authA)
        await withService(server, seed: { state in
            queue(waitingRide, in: &state)
            queue(sentRide, in: &state)
            state.ledger.startSend(sentRide, sendID: "send_" + String(repeating: "s", count: 32), attempt: 1,
                                   externalID: "bicino-" + sentRide.uuidString.lowercased(), now: rideStart)
            state.ledger.recordOutcome(sentRide, StravaRidePendingReport(
                outcome: .beingConfirmed, uploadID: "5", madeAt: rideStart
            ))
        }) { service, _ in
            service.mayStartFile = { false }
            let blocker = await service.runPass()
            expectEqual(server.paths, ["connection", "reports", "states"], "Light work needs no time for a file")
            expect(service.state.ledger[sentRide]?.send == nil, "The report is delivered")
            expectEqual(service.state.ledger[waitingRide]?.state, .pending, "The waiting ride is untouched")
            expect(StravaUploadExecution.didItsWork(blocker), "The wake did its work")

            server.connection = nil
            let failed = await service.runPass()
            expectEqual(failed, .waiting, "No network")
            expect(!StravaUploadExecution.didItsWork(failed), "is not reported as done")
        }
    }

    /// G5: the server repeats the ending with every status.
    @MainActor private static func testADismissedEndingStaysAway() async {
        let server = ScriptedServer()
        server.connection = endedJSON(authA, at: "2026-12-10T10:00:00.123Z")
        await withService(server, seed: { queue(waitingRide, in: &$0) }) { service, store in
            _ = await service.runPass()
            expectEqual(service.ending?.authorizationID, authA, "The ending shows")
            service.dismissEnding()
            expect(service.ending == nil, "Dismissed")
            _ = await service.runPass()
            expect(service.ending == nil, "The next status does not bring it back")

            await withClient(execute: server.execute) { client in
                let restarted = makeService(client, store: store)
                _ = await restarted.runPass()
                expect(restarted.ending == nil, "Nor does a restart")
                server.connection = endedJSON(authA, at: "2026-12-11T10:00:00Z")
                _ = await restarted.runPass()
                expect(restarted.ending != nil, "Another ending shows")
                do { try restarted.clearRecord() } catch { expect(false, "clearing failed: \(error)") }
                _ = await restarted.runPass()
                expect(restarted.ending == nil, "A cleared record brings nothing back")
            }
        }
    }

    /// G6: a pass hands its status on, and a tap that cannot go says why.
    @MainActor private static func testScreensFollowWhatTheSenderReads() async {
        let server = ScriptedServer()
        await withService(server, seed: { queue(waitingRide, in: &$0) }) { service, _ in
            var shown: [StravaConnectionStatusV1] = []
            service.onStatus = { shown.append($0) }
            let ride = candidate(waitingRide)
            _ = await service.runPass(look: true)
            expectEqual(shown.count, 0, "Offline: nothing to show")
            expectEqual(service.requestSend(ride, confirmed: question(ride)), .needsSignIn, "Nothing is known, so the sheet opens")
            expect(!service.connection.isPaused, "Unknown is no pause")

            server.connection = connectionJSON(authA, available: false)
            _ = await service.runPass(look: true)
            expectEqual(shown.last?.activityUploadAvailable, false, "The screens get the same status")
            expect(service.connection.isPaused, "Paused for the buttons")
            expectEqual(service.requestSend(ride, confirmed: question(ride)), .uploadPaused, "and for the sender")

            server.connection = connectionJSON(authA)
            _ = await service.runPass(look: true)
            expectEqual(shown.last?.activityUploadAvailable, true, "Available again")
            expect(!service.connection.isPaused, "for the buttons")
            expectEqual(service.requestSend(ride, confirmed: question(ride)), .queued, "and for the sender")
        }
        await withClient(execute: server.execute) { client in
            let locked = makeService(client, store: nil)
            if let status = try? await client.connectionStatus() { locked.update(connection: status) }
            expectEqual(locked.requestSend(candidate(waitingRide), confirmed: question(candidate(waitingRide))), .notStored, "An unreadable record says so")
        }
    }

    /// G4: the server names another authorization during a pass. The service
    /// reads the connection again, so the question can be answered.
    @MainActor private static func testALeftConnectionIsReadAgainAtOnce() async {
        let server = ScriptedServer()
        server.connection = connectionJSON(authA)
        server.afterConnection = connectionJSON(authB)
        server.statesAuthorization = authB
        await withService(server, seed: { queue(waitingRide, in: &$0) }) { service, _ in
            service.mayStartFile = { true }
            let blocker = await service.runPass()
            expectEqual(blocker, .connectionChanged, "The pass ran under A")
            expectEqual(server.paths, ["connection", "states", "connection"], "No request goes out under it")
            expectEqual(service.connection.authorizationID, authB, "The phone stands under B")
            expectEqual(service.heldRideCount, 1, "The rider can answer for the ride")
            service.answerHeldRides(send: true)
            expectEqual(service.state.ledger[waitingRide]?.authorizationID, authB, "Send moves it to B")
            expectEqual(service.state.ledger[waitingRide]?.riderChoseAccount, true, "with the rider's word")
        }
    }

    /// N2: the phone changes its Strava account while the question is open.
    /// The answer was for the first one, so the rider is asked once more.
    @MainActor private static func testAnAnswerForAnotherAccountQueuesNothing() async {
        let server = ScriptedServer()
        server.connection = connectionJSON(authB)
        await withService(server, seed: { $0.lastAuthorizationID = authB }) { service, _ in
            _ = await service.runPass()
            let ride = candidate(waitingRide)
            expectEqual(service.requestSend(ride, confirmed: question(ride, authA)), .needsAccountChoice,
                        "An answer about A")
            expect(service.state.ledger[waitingRide] == nil, "queues nothing under B")
            expectEqual(service.requestSend(ride, confirmed: question(ride, authB)), .queued, "Asked again about B")
            expectEqual(service.state.ledger[waitingRide]?.authorizationID, authB, "it goes there")
            expectEqual(service.state.ledger[waitingRide]?.riderAsked, true, "on the rider's word")
        }
    }
}

private func question(_ ride: StravaRideUploadCandidate, _ authorizationID: String = authA) -> StravaRideSendQuestion {
    StravaRideSendQuestion(.upload, record: nil, authorizationID: authorizationID)!
}

private let waitingRide = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
private let sentRide = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000002")!

private func candidate(_ id: UUID) -> StravaRideUploadCandidate {
    .init(workoutID: id, startDate: rideStart, endDate: rideStart.addingTimeInterval(120),
          activeDuration: 90, distanceMeters: 500)
}

private func queue(_ id: UUID, in state: inout StravaRideUploadStoredState) {
    _ = state.ledger.requestByRider(candidate(id), authorizationID: authA, now: rideStart)
    state.lastAuthorizationID = authA
}

private func connectionJSON(_ authorizationID: String, available: Bool = true) -> String {
    """
    {"enabled":true,"connected":true,"connectedAt":"2026-12-01T10:00:00Z","grantedScopes":["read"],
     "canReadPrivateRoutes":false,"activityUploadAvailable":\(available),"canUploadActivities":false,
     "authorization":{"id":"\(authorizationID)","signInConfirmed":true,
     "grantedScopes":["read","activity:write"],"otherPhones":0}}
    """
}

private func endedJSON(_ authorizationID: String, at time: String) -> String {
    """
    {"enabled":true,"connected":false,"connectedAt":null,"grantedScopes":[],"canReadPrivateRoutes":false,
     "activityUploadAvailable":true,"canUploadActivities":false,
     "ended":{"authorizationId":"\(authorizationID)","reason":"revoked","endedAt":"\(time)","deletedAt":null}}
    """
}

/// Answers by path. No connection answer means no network.
private final class ScriptedServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _connection: String?
    private var _paths: [String] = []
    /// Replaces the connection answer once it has been given.
    var afterConnection: String?
    var statesAuthorization = authA
    var connection: String? {
        get { lock.lock(); defer { lock.unlock() }; return _connection }
        set { lock.lock(); _connection = newValue; lock.unlock() }
    }
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return _paths }

    private func answer(_ name: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        _paths.append(name)
        switch name {
        case "connection":
            let answer = _connection
            if let next = afterConnection { _connection = next }
            return answer
        case "reports": return #"{"answer":"beingConfirmed"}"#
        case "states": return "{\"authorizationId\":\"\(statesAuthorization)\",\"rides\":[]}"
        default: return nil
        }
    }

    var execute: StravaHTTPRequestExecutor {
        { request in
            guard let name = request.url?.lastPathComponent, let body = self.answer(name) else {
                throw URLError(.notConnectedToInternet)
            }
            return httpResponse(for: request, status: 200, body: body)
        }
    }
}

@MainActor
private func makeService(_ client: StravaIntegrationClient, store: StravaRideUploadStore?) -> StravaRideUploadService {
    StravaRideUploadService(client: client, healthStore: HKHealthStore(), appBundleID: "test",
                            store: store, now: { fixedNow })
}

@MainActor
private func withService(
    _ server: ScriptedServer,
    seed: (inout StravaRideUploadStoredState) -> Void,
    body: @escaping @MainActor (StravaRideUploadService, StravaRideUploadStore) async -> Void
) async {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("StravaRideUploadClientTests-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = StravaRideUploadStore(fileURL: folder.appendingPathComponent("state.json"))
    var state = StravaRideUploadStoredState()
    seed(&state)
    do { try store.commit(&state, replacing: nil) } catch { expect(false, "seed failed: \(error)") }
    await withClient(execute: server.execute) { client in
        await body(makeService(client, store: store), store)
    }
}
