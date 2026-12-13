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

private func sampleGrantRequest(
    requestID: UUID = UUID(),
    workoutID: UUID = UUID(),
    authorizationID: String = authA
) -> StravaGrantRequest {
    StravaGrantRequest(
        requestId: requestID,
        workoutId: workoutID,
        startedAt: StravaRideFileWriter.timestamp(rideStart),
        endedAt: StravaRideFileWriter.timestamp(rideStart.addingTimeInterval(120)),
        authorizationId: authorizationID,
        recordId: sampleRecordID.uuidString.lowercased(),
        earlierSendStarted: false,
        riderAsked: false,
        riderChoseAccount: false
    )
}

private func sampleReport(sendID: String = "send_" + String(repeating: "s", count: 32)) -> StravaSendReport {
    StravaSendReport(
        sendId: sendID,
        recordId: sampleRecordID.uuidString.lowercased(),
        outcome: "onStrava",
        uploadId: nil,
        activityId: "88"
    )
}

@main
struct StravaRideUploadClientTests {
    @MainActor
    static func main() async {
        await testRequestRideGrantErrorAndRefusalContracts()
        await testReportRideSendTerminalUnknownSendVsGenericErrors()
        await testClientAndRunnerIntegration()
        if failures > 0 {
            print("\(failures) Strava ride upload client check(s) failed")
            exit(1)
        }
        print("Strava ride upload client tests passed")
    }

    @MainActor
    static func testRequestRideGrantErrorAndRefusalContracts() async {
        // HTTP permission failures map to StravaRideUploadTokenError.permissionNeeded.
        let permissionCases: [(String, Int, String)] = [
            ("401 strava_not_connected", 401, #"{"code":"strava_not_connected","message":"Not connected"}"#),
            ("404 strava_activity_upload_unavailable", 404, #"{"code":"strava_activity_upload_unavailable","message":"Unavailable"}"#),
            ("403 strava_activity_scope_required", 403, #"{"code":"strava_activity_scope_required","message":"Scope required"}"#),
            ("403 strava_scope_required", 403, #"{"code":"strava_scope_required","message":"Scope required"}"#),
        ]
        for (label, status, body) in permissionCases {
            await withClient(execute: { request in
                httpResponse(for: request, status: status, body: body)
            }) { client in
                do {
                    _ = try await client.requestRideGrant(sampleGrantRequest())
                    expect(false, "\(label): must throw permissionNeeded")
                } catch {
                    expectEqual(
                        error as? StravaRideUploadTokenError,
                        .permissionNeeded,
                        "\(label): translates to StravaRideUploadTokenError.permissionNeeded"
                    )
                }
            }
        }

        // Transient HTTP errors translate to StravaRideUploadTokenError.unavailable.
        await withClient(execute: { request in
            httpResponse(
                for: request,
                status: 429,
                body: #"{"code":"strava_rate_limited","message":"Slow down"}"#,
                headers: ["Retry-After": "120"]
            )
        }) { client in
            do {
                _ = try await client.requestRideGrant(sampleGrantRequest())
                expect(false, "429 must throw unavailable with Retry-After")
            } catch {
                expectEqual(
                    error as? StravaRideUploadTokenError,
                    .unavailable(retryAfterSeconds: 120),
                    "429 preserves Retry-After"
                )
            }
        }

        await withClient(execute: { request in
            httpResponse(
                for: request,
                status: 503,
                body: #"{"code":"strava_temporarily_unavailable","message":"Busy"}"#
            )
        }) { client in
            do {
                _ = try await client.requestRideGrant(sampleGrantRequest())
                expect(false, "503 must throw unavailable")
            } catch {
                expectEqual(
                    error as? StravaRideUploadTokenError,
                    .unavailable(retryAfterSeconds: nil),
                    "503 maps to unavailable"
                )
            }
        }

        // 200 permission answers throw StravaRideUploadTokenError.permissionNeeded.
        for answer in ["needsRiderOK", "needsPermission"] {
            await withClient(execute: { request in
                httpResponse(
                    for: request,
                    status: 200,
                    body: #"{"answer":"\#(answer)","authorizationId":"\#(authA)"}"#
                )
            }) { client in
                do {
                    _ = try await client.requestRideGrant(sampleGrantRequest(authorizationID: authA))
                    expect(false, "\(answer): must throw permissionNeeded")
                } catch {
                    expectEqual(
                        error as? StravaRideUploadTokenError,
                        .permissionNeeded,
                        "\(answer): maps to permissionNeeded"
                    )
                }
            }
        }

        // 200 grant refusals remain StravaGrantRefusal.
        for answer in ["alreadyOnStrava", "couldNotConfirm"] {
            await withClient(execute: { request in
                httpResponse(
                    for: request,
                    status: 200,
                    body: #"{"answer":"\#(answer)","authorizationId":"\#(authA)"}"#
                )
            }) { client in
                do {
                    _ = try await client.requestRideGrant(sampleGrantRequest(authorizationID: authA))
                    expect(false, "\(answer): must throw StravaGrantRefusal")
                } catch {
                    expectEqual(
                        error as? StravaGrantRefusal,
                        StravaGrantRefusal(answer: answer),
                        "\(answer): preserves StravaGrantRefusal"
                    )
                }
            }
        }

        // Valid 200 grant succeeds.
        let reqID = UUID()
        let workoutID = UUID()
        let sendID = "send_" + String(repeating: "g", count: 32)
        let externalID = StravaRideUploadAPI.externalID(for: workoutID)
        let expiresAt = StravaRideFileWriter.timestamp(fixedNow.addingTimeInterval(3600))
        await withClient(execute: { request in
            httpResponse(
                for: request,
                status: 200,
                body: """
                {"answer":"grant","authorizationId":"\(authA)","requestId":"\(reqID.uuidString.lowercased())",\
                "sendId":"\(sendID)","externalId":"\(externalID)","accessToken":"\(sampleAccessToken)",\
                "tokenExpiresAt":"\(expiresAt)"}
                """
            )
        }) { client in
            let grant = try await client.requestRideGrant(
                sampleGrantRequest(requestID: reqID, workoutID: workoutID, authorizationID: authA)
            )
            expectEqual(grant.requestID, reqID, "grant requestID")
            expectEqual(grant.authorizationID, authA, "grant authorizationID")
            expectEqual(grant.sendID, sendID, "grant sendID")
            expectEqual(grant.externalID, externalID, "grant externalID")
            expectEqual(grant.credential.accessToken, sampleAccessToken, "grant token")
        }

        // StravaRideUploadTokenError.init(_:) preserves existing token errors.
        expectEqual(
            StravaRideUploadTokenError(StravaRideUploadTokenError.permissionNeeded),
            .permissionNeeded,
            "idempotent permissionNeeded"
        )
    }

    @MainActor
    static func testReportRideSendTerminalUnknownSendVsGenericErrors() async {
        // Accepted report answers succeed.
        for answer in ["alreadyOnStrava", "needsRiderOK"] {
            await withClient(execute: { request in
                httpResponse(for: request, status: 200, body: #"{"answer":"\#(answer)"}"#)
            }) { client in
                try await client.reportRideSend(sampleReport())
            }
        }

        // Explicit 404 strava_send_unknown throws StravaSendReportError.unknownSend.
        await withClient(execute: { request in
            httpResponse(
                for: request,
                status: 404,
                body: #"{"code":"strava_send_unknown","message":"Send unknown"}"#
            )
        }) { client in
            do {
                try await client.reportRideSend(sampleReport())
                expect(false, "404 strava_send_unknown must throw unknownSend")
            } catch {
                expectEqual(
                    error as? StravaSendReportError,
                    .unknownSend,
                    "explicit strava_send_unknown maps to StravaSendReportError.unknownSend"
                )
            }
        }

        // Generic 404 and other errors must NOT map to StravaSendReportError.unknownSend.
        let nonTerminalCases: [(String, Int, String, StravaIntegrationClientError)] = [
            ("generic 404", 404, #"{"detail":"Not Found"}"#, .server(code: "unknown", status: 404)),
            ("other 404 code", 404, #"{"code":"other_not_found","message":"Missing"}"#, .server(code: "other_not_found", status: 404)),
            ("404 strava_route_unavailable", 404, #"{"code":"strava_route_unavailable","message":"Unavailable"}"#, .routeUnavailable),
            ("401 strava_not_connected", 401, #"{"code":"strava_not_connected","message":"Not connected"}"#, .notConnected),
            ("503 strava_temporarily_unavailable", 503, #"{"code":"strava_temporarily_unavailable","message":"Busy"}"#, .unavailable),
        ]
        for (label, status, body, expected) in nonTerminalCases {
            await withClient(execute: { request in
                httpResponse(for: request, status: status, body: body)
            }) { client in
                do {
                    try await client.reportRideSend(sampleReport())
                    expect(false, "\(label): must throw")
                } catch {
                    expect(error as? StravaSendReportError == nil, "\(label): must not throw unknownSend")
                    expectEqual(error as? StravaIntegrationClientError, expected, "\(label): keeps client error")
                }
            }
        }
    }

    @MainActor
    static func testClientAndRunnerIntegration() async {
        // 1. 401 strava_not_connected and 404 strava_activity_upload_unavailable
        // surface as .permissionNeeded without postponing, while 503 waits.
        for (label, status, body, expectedBlocker, expectsPostpone) in [
            ("401 not connected", 401, #"{"code":"strava_not_connected","message":"Not connected"}"#, StravaRideUploadBlocker.permissionNeeded, false),
            ("404 upload unavailable", 404, #"{"code":"strava_activity_upload_unavailable","message":"Unavailable"}"#, StravaRideUploadBlocker.permissionNeeded, false),
            ("503 transient", 503, #"{"code":"strava_temporarily_unavailable","message":"Busy"}"#, StravaRideUploadBlocker.waiting, true),
        ] {
            await withClient(execute: { request in
                httpResponse(for: request, status: status, body: body)
            }) { client in
                let workoutID = UUID()
                var ledger = StravaRideUploadLedger()
                var settings = StravaRideUploadSettings()
                settings.enabledSince = rideStart.addingTimeInterval(-60)
                settings.authorizationID = authA
                ledger.note([
                    .init(workoutID: workoutID, startDate: rideStart, endDate: rideStart.addingTimeInterval(120),
                          activeDuration: 90, distanceMeters: 500),
                ], settings: settings, now: fixedNow)

                let uploads = UploadCounter()
                let env = StravaRideUploadEnvironment(
                    now: { fixedNow },
                    ride: { id in sampleRide(workoutID: id) },
                    currentAuthorization: { authA },
                    grant: { query in try await client.requestRideGrant(query) },
                    report: { report in try await client.reportRideSend(report) },
                    accessToken: { sampleAccessToken },
                    send: { _, _ in
                        uploads.increment()
                        return StravaRideUploadResponse(status: 201, retryAfter: nil, body: Data(#"{"id":1,"activity_id":2}"#.utf8))
                    },
                    creator: { _, _ in .bicinoOne },
                    save: { _, _ in true }
                )
                let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
                expectEqual(blocker, expectedBlocker, "\(label): runner blocker")
                expectEqual(ledger[workoutID]?.notBefore != nil, expectsPostpone, "\(label): postpone behavior")
                expectEqual(uploads.count, 0, "\(label): nothing uploaded")
            }
        }

        // 2. Explicit 404 strava_send_unknown unblocks Account B's ride without
        // retrying Account A's upload; generic 404 leaves pendingReport intact.
        for (label, isExplicitUnknownSend) in [
            ("explicit strava_send_unknown", true),
            ("generic 404", false),
        ] {
            let rideA = UUID()
            let rideB = UUID()
            let sendA = "send_" + String(repeating: "a", count: 32)
            let sendB = "send_" + String(repeating: "b", count: 32)
            let expiresAt = StravaRideFileWriter.timestamp(fixedNow.addingTimeInterval(3600))
            await withClient(execute: { request in
                let path = request.url?.path ?? ""
                if path == "/v1/integrations/strava/rides/reports" {
                    let bodyText = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                    if bodyText.contains(sendA) {
                        if isExplicitUnknownSend {
                            return httpResponse(
                                for: request,
                                status: 404,
                                body: #"{"code":"strava_send_unknown","message":"Unknown send"}"#
                            )
                        }
                        return httpResponse(for: request, status: 404, body: #"{"detail":"Not Found"}"#)
                    }
                    return httpResponse(for: request, status: 200, body: #"{"answer":"alreadyOnStrava"}"#)
                }
                if path == "/v1/integrations/strava/rides/send-requests",
                   let body = request.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let reqID = json["requestId"] as? String {
                    let externalID = StravaRideUploadAPI.externalID(for: rideB)
                    return httpResponse(
                        for: request,
                        status: 200,
                        body: """
                        {"answer":"grant","authorizationId":"\(authB)","requestId":"\(reqID)",\
                        "sendId":"\(sendB)","externalId":"\(externalID)","accessToken":"\(sampleAccessToken)",\
                        "tokenExpiresAt":"\(expiresAt)"}
                        """
                    )
                }
                return httpResponse(for: request, status: 500, body: #"{"code":"unexpected","message":"Unexpected"}"#)
            }) { client in
                var ledger = StravaRideUploadLedger()
                ledger.recordID = sampleRecordID
                var settings = StravaRideUploadSettings()
                settings.enabledSince = rideStart.addingTimeInterval(-60)
                settings.authorizationID = authA
                ledger.note([
                    .init(workoutID: rideA, startDate: rideStart, endDate: rideStart.addingTimeInterval(120),
                          activeDuration: 90, distanceMeters: 500),
                ], settings: settings, now: fixedNow)
                ledger.apply(.sendStarted(creator: .bicinoOne), to: rideA, now: fixedNow)
                ledger.apply(.finished(activityID: 42), to: rideA, now: fixedNow)
                ledger.records[0].requestID = UUID()
                ledger.records[0].pendingReport = StravaSendReport(
                    sendId: sendA,
                    recordId: sampleRecordID.uuidString.lowercased(),
                    outcome: "onStrava",
                    activityId: "42"
                )
                settings.authorizationID = authB
                ledger.note([
                    .init(workoutID: rideB, startDate: rideStart.addingTimeInterval(200),
                          endDate: rideStart.addingTimeInterval(320), activeDuration: 90, distanceMeters: 500),
                ], settings: settings, now: fixedNow)

                let uploads = UploadCounter()
                let env = StravaRideUploadEnvironment(
                    now: { fixedNow },
                    ride: { id in sampleRide(workoutID: id) },
                    currentAuthorization: { authB },
                    grant: { query in try await client.requestRideGrant(query) },
                    report: { report in try await client.reportRideSend(report) },
                    accessToken: { sampleAccessToken },
                    send: { _, _ in
                        uploads.increment()
                        return StravaRideUploadResponse(status: 201, retryAfter: nil, body: Data(#"{"id":55,"activity_id":56}"#.utf8))
                    },
                    creator: { _, _ in .bicinoOne },
                    save: { _, _ in true }
                )
                let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
                if isExplicitUnknownSend {
                    expect(blocker == nil, "\(label): unblocks queue")
                    expect(ledger[rideA]?.pendingReport == nil, "\(label): clears pendingReport")
                    expect(ledger[rideA]?.requestID == nil, "\(label): clears requestID")
                    expectEqual(ledger[rideA]?.earlierSendStarted, true, "\(label): keeps earlierSendStarted")
                    expectEqual(ledger[rideA]?.authorizationID, authA, "\(label): keeps original authorization")
                    expectEqual(ledger[rideB]?.state, .done, "\(label): ride B uploads")
                    expectEqual(uploads.count, 1, "\(label): only ride B uploaded")
                } else {
                    expectEqual(blocker, .waiting, "\(label): waits on generic 404")
                    expect(ledger[rideA]?.pendingReport != nil, "\(label): keeps pendingReport")
                    expectEqual(ledger[rideB]?.state, .pending, "\(label): ride B waits")
                    expectEqual(uploads.count, 0, "\(label): nothing uploaded")
                }
            }
        }

        // 3. Stale-bound pending ride (with an accepted 200 pending report) and a
        // legacy unbound .accepted ride ahead of a valid Account B ride do not block
        // Account B from getting a grant, uploading, and reporting through the client.
        do {
            let legacyAccepted = UUID()
            let stalePending = UUID()
            let rideB = UUID()
            let sendStale = "send_" + String(repeating: "c", count: 32)
            let sendB = "send_" + String(repeating: "d", count: 32)
            let expiresAt = StravaRideFileWriter.timestamp(fixedNow.addingTimeInterval(3600))
            await withClient(execute: { request in
                let path = request.url?.path ?? ""
                if path == "/v1/integrations/strava/rides/reports" {
                    return httpResponse(for: request, status: 200, body: #"{"answer":"alreadyOnStrava"}"#)
                }
                if path == "/v1/integrations/strava/rides/send-requests",
                   let body = request.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let reqID = json["requestId"] as? String,
                   let workoutIDString = json["workoutId"] as? String,
                   workoutIDString.caseInsensitiveCompare(rideB.uuidString) == .orderedSame {
                    let externalID = StravaRideUploadAPI.externalID(for: rideB)
                    return httpResponse(
                        for: request,
                        status: 200,
                        body: """
                        {"answer":"grant","authorizationId":"\(authB)","requestId":"\(reqID)",\
                        "sendId":"\(sendB)","externalId":"\(externalID)","accessToken":"\(sampleAccessToken)",\
                        "tokenExpiresAt":"\(expiresAt)"}
                        """
                    )
                }
                return httpResponse(for: request, status: 500, body: #"{"code":"unexpected","message":"Unexpected"}"#)
            }) { client in
                var ledger = StravaRideUploadLedger()
                ledger.recordID = sampleRecordID
                var settings = StravaRideUploadSettings()
                settings.enabledSince = rideStart.addingTimeInterval(-60)
                settings.authorizationID = nil
                ledger.note([
                    .init(workoutID: legacyAccepted, startDate: rideStart, endDate: rideStart.addingTimeInterval(120),
                          activeDuration: 90, distanceMeters: 500),
                ], settings: settings, now: fixedNow)
                ledger.apply(.sendStarted(creator: .bicinoOne), to: legacyAccepted, now: fixedNow)
                ledger.apply(.accepted(uploadID: 777), to: legacyAccepted, now: fixedNow)
                ledger.records[0].earlierSendStarted = nil
                ledger.records[0].notBefore = fixedNow.addingTimeInterval(-10)

                settings.authorizationID = authA
                ledger.note([
                    .init(workoutID: stalePending, startDate: rideStart.addingTimeInterval(150),
                          endDate: rideStart.addingTimeInterval(270), activeDuration: 90, distanceMeters: 500),
                ], settings: settings, now: fixedNow)
                ledger.apply(.sendStarted(creator: .bicinoOne), to: stalePending, now: fixedNow)
                ledger.apply(.notSent(until: fixedNow.addingTimeInterval(-10), detail: nil), to: stalePending, now: fixedNow)
                ledger.records[1].requestID = UUID()
                ledger.records[1].pendingReport = StravaSendReport(
                    sendId: sendStale,
                    recordId: sampleRecordID.uuidString.lowercased(),
                    outcome: "neverStarted"
                )

                settings.authorizationID = authB
                ledger.note([
                    .init(workoutID: rideB, startDate: rideStart.addingTimeInterval(300),
                          endDate: rideStart.addingTimeInterval(420), activeDuration: 90, distanceMeters: 500),
                ], settings: settings, now: fixedNow)

                let uploads = UploadCounter()
                let env = StravaRideUploadEnvironment(
                    now: { fixedNow },
                    ride: { id in sampleRide(workoutID: id) },
                    currentAuthorization: { authB },
                    grant: { query in try await client.requestRideGrant(query) },
                    report: { report in try await client.reportRideSend(report) },
                    accessToken: { sampleAccessToken },
                    send: { _, _ in
                        uploads.increment()
                        return StravaRideUploadResponse(status: 201, retryAfter: nil, body: Data(#"{"id":65,"activity_id":66}"#.utf8))
                    },
                    creator: { _, _ in .bicinoOne },
                    save: { _, _ in true }
                )
                let blocker = await StravaRideUploadRunner.runAutomaticWork(on: &ledger, environment: env)
                expect(blocker == nil, "stale and legacy records do not block Account B through client")
                expectEqual(ledger[legacyAccepted]?.state, .checkStrava, "legacy accepted settled to checkStrava")
                expectEqual(ledger[legacyAccepted]?.reconciliationOnly, true, "legacy accepted is reconciliation-only")
                expect(!ledger.requestByRider(legacyAccepted, now: fixedNow), "legacy accepted refuses manual retry")
                expect(ledger[stalePending]?.pendingReport == nil, "stale pending report delivered")
                expectEqual(ledger[stalePending]?.state, .pending, "stale pending stays pending")
                expectEqual(ledger[stalePending]?.authorizationID, authA, "stale pending keeps Account A binding")
                expectEqual(ledger[rideB]?.state, .done, "Account B ride uploaded and completed")
                expectEqual(uploads.count, 1, "only Account B ride hit Strava")
            }
        }
    }
}
