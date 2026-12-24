import Foundation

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
        if failures > 0 { exit(1) }
        print("Strava ride upload client tests passed")
    }
}
