#if DEBUG
import Foundation

/// The upload plan's "Strava test", part 1. Debug builds only, built from a
/// branch and never merged.
///
/// Started with `--strava-upload-probe=<scenario>`. A scenario that sends a
/// ride is run only after the account's owner agreed to it. The rides are
/// made-up loops at ten past three at night, uploaded as Only You and named
/// so they can be found and deleted on strava.com.
///
/// The console gets one finding per question, without Strava's numbers or
/// anything about the account. Strava's full answers stay in a file inside
/// the app's own folder on this phone.
@MainActor
final class StravaUploadProbe {
    static let argumentPrefix = "--strava-upload-probe="
    private static var running: StravaUploadProbe?

    static func startIfRequested(client: StravaIntegrationClient) {
        guard let argument = ProcessInfo.processInfo.arguments.first(where: {
            $0.hasPrefix(argumentPrefix)
        }) else { return }
        let probe = StravaUploadProbe(client: client)
        running = probe
        Task { await probe.run(String(argument.dropFirst(argumentPrefix.count))) }
    }

    // MARK: - What is remembered between runs

    private struct State: Codable {
        struct Upload: Codable {
            var label: String
            var uploadID: Int64
            var activityID: Int64?
            var sentAt: Date
        }

        var rideID = UUID()
        var overlapRideID = UUID()
        var start: Date
        var createdAt = Date()
        var uploads: [Upload] = []
    }

    private struct Answer {
        var http: Int
        var uploadID: Int64?
        var externalID: String?
        var error: String?
        var status: String?
        var activityID: Int64?

        init(_ response: StravaRideUploadResponse) {
            http = response.status
            let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
            uploadID = (json["id"] as? NSNumber)?.int64Value
            externalID = json["external_id"] as? String
            status = json["status"] as? String
            activityID = (json["activity_id"] as? NSNumber)?.int64Value
            var text = (json["error"] as? String) ?? ""
            if text.isEmpty, let message = json["message"] as? String {
                // A refusal: {"message": "...", "errors": [{"resource", "field", "code"}]}.
                let details = (json["errors"] as? [[String: Any]] ?? []).map { item in
                    ["resource", "field", "code"].compactMap { item[$0] as? String }.joined(separator: "/")
                }
                text = ([message] + details).joined(separator: " | ")
            }
            error = text.isEmpty ? nil : text
        }
    }

    private enum ProbeError: Error {
        case noState
        case noFile
        case noUploadID
    }

    private let client: StravaIntegrationClient
    private let send = StravaRideUploadTransport.send(using: StravaRideUploadTransport.makeSession())
    private var scenario = ""

    private init(client: StravaIntegrationClient) {
        self.client = client
    }

    // MARK: - Scenarios

    private func run(_ name: String) async {
        scenario = name
        // The app's own start-up comes first.
        try? await Task.sleep(for: .seconds(4))
        say("start")
        do {
            switch name {
            case "first": try await first()
            case "overlap": try await overlap()
            case "after-delete": try await afterDelete()
            case "status": try await status()
            case "hold-token": try await holdToken()
            case "forget": forget()
            default: say("unknown scenario")
            }
        } catch {
            say("stopped: \(describe(error))")
        }
        say("end")
    }

    /// Questions 1, 4 (first two cases) and 8: one made-up ride, the same file
    /// again while Strava is still working on it, and again once it is done.
    private func first() async throws {
        if loadState() != nil {
            say("already run. Use 'forget' to start over; earlier test rides stay on Strava until deleted")
            return
        }
        var state = State(start: Self.nightStart())
        let token = try await client.rideUploadToken()
        let file = try file(for: ride(id: state.rideID, start: state.start, shift: 0, radius: 600))
        let sent = StravaRideUploadAPI.externalID(for: state.rideID)

        let one = try await post(file, rideID: state.rideID, token: token, kind: "first")
        say("Q1 answer to the post: http=\(one.http) upload_id=\(yesNo(one.uploadID)) "
            + "external_id=\(echo(sent: sent, returned: one.externalID)) status=\(scrub(one.status)) "
            + "error=\(scrub(one.error)) activity_in_answer=\(yesNo(one.activityID))")
        remember(one, as: "first", in: &state)

        let two = try await post(file, rideID: state.rideID, token: token, kind: "same-while-processing")
        say("Q4 same file while the first is processing, answer to the post: http=\(two.http) "
            + "upload_id=\(yesNo(two.uploadID)) status=\(scrub(two.status)) "
            + "error=\(duplicateOrText(two.error, state))")
        remember(two, as: "same-while-processing", in: &state)

        if let id = one.uploadID {
            let done = try await poll(id, token: token, kind: "first")
            update(done.answer, uploadID: id, in: &state)
            say("Q8 first send: \(done.answer.activityID == nil ? "no activity" : "activity") after "
                + "\(done.seconds)s and \(done.reads) reads, status=\(scrub(done.answer.status)) "
                + "error=\(duplicateOrText(done.answer.error, state))")
            say("Q1 upload status: external_id=\(echo(sent: sent, returned: done.answer.externalID))")
        }
        if let id = two.uploadID {
            let done = try await poll(id, token: token, kind: "same-while-processing")
            update(done.answer, uploadID: id, in: &state)
            say("Q4 same file while the first is processing, upload status: "
                + "\(sameActivity(done.answer.activityID, state)) status=\(scrub(done.answer.status)) "
                + "error=\(duplicateOrText(done.answer.error, state))")
        }

        let three = try await post(file, rideID: state.rideID, token: token, kind: "same-after-done")
        say("Q4 same file after the first is done, answer to the post: http=\(three.http) "
            + "upload_id=\(yesNo(three.uploadID)) status=\(scrub(three.status)) "
            + "error=\(duplicateOrText(three.error, state))")
        remember(three, as: "same-after-done", in: &state)
        if let id = three.uploadID {
            let done = try await poll(id, token: token, kind: "same-after-done")
            update(done.answer, uploadID: id, in: &state)
            say("Q4 same file after the first is done, upload status: "
                + "\(sameActivity(done.answer.activityID, state)) status=\(scrub(done.answer.status)) "
                + "error=\(duplicateOrText(done.answer.error, state))")
        }
        save(state)
        sayActivityCount(state)
    }

    /// Question 11, first half: another ride at the same time, under another
    /// name, as if it came from another app.
    private func overlap() async throws {
        guard var state = loadState() else { throw ProbeError.noState }
        let token = try await client.rideUploadToken()
        let file = try file(for: ride(id: state.overlapRideID, start: state.start, shift: 0.02, radius: 400))
        let answer = try await post(file, rideID: state.overlapRideID, token: token, kind: "overlap")
        say("Q11 another ride at the same time, answer to the post: http=\(answer.http) "
            + "upload_id=\(yesNo(answer.uploadID)) status=\(scrub(answer.status)) "
            + "error=\(duplicateOrText(answer.error, state))")
        remember(answer, as: "overlap", in: &state)
        if let id = answer.uploadID {
            let done = try await poll(id, token: token, kind: "overlap")
            update(done.answer, uploadID: id, in: &state)
            say("Q11 another ride at the same time, upload status: "
                + "\(sameActivity(done.answer.activityID, state)) status=\(scrub(done.answer.status)) "
                + "error=\(duplicateOrText(done.answer.error, state))")
        }
        save(state)
        sayActivityCount(state)
    }

    /// Questions 4 (last case) and 5: run after the test activities were
    /// deleted on strava.com.
    private func afterDelete() async throws {
        guard var state = loadState() else { throw ProbeError.noState }
        let token = try await client.rideUploadToken()
        try await sayStatuses(state, token: token, moment: "after the activity was deleted")
        let file = try file(for: ride(id: state.rideID, start: state.start, shift: 0, radius: 600))
        let answer = try await post(file, rideID: state.rideID, token: token, kind: "same-after-delete")
        say("Q4 same file after the activity was deleted, answer to the post: http=\(answer.http) "
            + "upload_id=\(yesNo(answer.uploadID)) status=\(scrub(answer.status)) "
            + "error=\(duplicateOrText(answer.error, state))")
        let known = Set(state.uploads.compactMap(\.activityID))
        remember(answer, as: "same-after-delete", in: &state)
        if let id = answer.uploadID {
            let done = try await poll(id, token: token, kind: "same-after-delete")
            update(done.answer, uploadID: id, in: &state)
            let outcome = done.answer.activityID.map { known.contains($0) ? "the deleted activity" : "a new activity" }
            say("Q4 same file after the activity was deleted, upload status: "
                + "result=\(outcome ?? "no activity") status=\(scrub(done.answer.status)) "
                + "error=\(duplicateOrText(done.answer.error, state))")
            if let outcome, outcome == "a new activity" {
                say("one more test activity is on Strava now and needs deleting")
            }
        }
        save(state)
    }

    /// Question 5: what the upload status says now. Costs one read per upload.
    private func status() async throws {
        guard let state = loadState() else { throw ProbeError.noState }
        let token = try await client.rideUploadToken()
        let hours = Int(Date().timeIntervalSince(state.createdAt) / 3_600)
        try await sayStatuses(state, token: token, moment: "\(hours) h after sending")
        if hours > 7 * 24 {
            say("the remembered uploads are older than seven days: run 'forget'")
        }
    }

    /// Question 9: keeps one token for eight minutes and asks Strava with it
    /// every half minute, while a second phone signs in for routes only.
    private func holdToken() async throws {
        guard let state = loadState() else { throw ProbeError.noState }
        guard let uploadID = state.uploads.first?.uploadID else { throw ProbeError.noUploadID }
        let token = try await client.rideUploadToken()
        say("Q9 holding one token for eight minutes: sign in on the second phone now")
        var last: Int?
        for round in 0..<16 {
            let answer = try await read(uploadID, token: token, kind: "hold-token")
            if answer.http != last {
                say("Q9 held token after \(round * 30)s: http=\(answer.http) error=\(scrub(answer.error))")
                last = answer.http
            }
            try await Task.sleep(for: .seconds(30))
        }
        say("Q9 held token at the end: http=\(last.map(String.init) ?? "none")")
        do {
            let fresh = try await client.rideUploadToken()
            let answer = try await read(uploadID, token: fresh, kind: "hold-token-fresh")
            say("Q9 a new token from Bicino's server: http=\(answer.http) error=\(scrub(answer.error))")
        } catch {
            say("Q9 a new token from Bicino's server: \(describe(error))")
        }
    }

    private func forget() {
        try? FileManager.default.removeItem(at: Self.folder)
        say("forgot the remembered uploads and Strava's answers on this phone")
    }

    // MARK: - Talking to Strava

    private func post(
        _ file: Data, rideID: UUID, token: StravaRideUploadToken, kind: String
    ) async throws -> Answer {
        let boundary = "bicino-probe-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        let externalID = StravaRideUploadAPI.externalID(for: rideID)
        field("data_type", StravaRideFileFormat.tcx.compressedDataType)
        field("external_id", externalID)
        field("sport_type", "Ride")
        // Only for test rides: private, and named so they can be found.
        field("visibility", "only_me")
        field("name", "Bicino test ride (delete me)")
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(externalID).tcx.gz\"\r\n".utf8
        ))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(file)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let request = StravaRideUploadAPI.uploadRequest(
            accessToken: token.accessToken, workoutID: rideID, format: .tcx, boundary: boundary
        )
        let response = try await send(request, body)
        keep(kind: "post " + kind, response)
        return Answer(response)
    }

    private func read(_ uploadID: Int64, token: StravaRideUploadToken, kind: String) async throws -> Answer {
        let response = try await send(
            StravaRideUploadAPI.statusRequest(accessToken: token.accessToken, uploadID: uploadID), nil
        )
        keep(kind: "status " + kind, response)
        return Answer(response)
    }

    /// Asks a few times, further and further apart, so the app's shared read
    /// limit at Strava is hardly touched.
    private func poll(
        _ uploadID: Int64, token: StravaRideUploadToken, kind: String
    ) async throws -> (answer: Answer, seconds: Int, reads: Int) {
        let started = Date()
        var answer: Answer?
        var reads = 0
        for wait in [1, 1, 2, 3, 5, 8, 13] {
            try await Task.sleep(for: .seconds(wait))
            let next = try await read(uploadID, token: token, kind: kind)
            reads += 1
            answer = next
            if next.http != 200 || next.activityID != nil || next.error != nil { break }
        }
        guard let answer else { throw ProbeError.noUploadID }
        return (answer, Int(Date().timeIntervalSince(started).rounded()), reads)
    }

    private func sayStatuses(_ state: State, token: StravaRideUploadToken, moment: String) async throws {
        for upload in state.uploads {
            let answer = try await read(upload.uploadID, token: token, kind: "status")
            say("Q5 upload status of '\(upload.label)' \(moment): http=\(answer.http) "
                + "status=\(scrub(answer.status)) error=\(duplicateOrText(answer.error, state)) "
                + "activity_in_answer=\(yesNo(answer.activityID))")
        }
    }

    // MARK: - The made-up ride

    /// Ten past three at night, three days ago, in this phone's time zone.
    private static func nightStart() -> Date {
        let calendar = Calendar.current
        let day = Date().addingTimeInterval(-3 * 24 * 3_600)
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        parts.hour = 3
        parts.minute = 10
        return calendar.date(from: parts) ?? day
    }

    /// A quarter of an hour round a circle, a point every five seconds.
    private func ride(id: UUID, start: Date, shift: Double, radius: Double) -> StravaRideUploadRide {
        let duration: TimeInterval = 15 * 60
        let speed = 6.0
        let latitude = 1.305 + shift
        let longitude = 103.855 + shift
        var ride = StravaRideUploadRide(
            workoutID: id, startDate: start, endDate: start + duration, activeDuration: duration,
            distanceMeters: speed * duration, activeKilocalories: 150
        )
        for step in stride(from: 0.0, through: duration, by: 5) {
            let angle = speed * step / radius
            ride.locations.append(.init(
                time: start + step,
                latitude: latitude + radius * cos(angle) / 111_320,
                longitude: longitude + radius * sin(angle) / (111_320 * cos(latitude * .pi / 180)),
                altitudeMeters: 20
            ))
            ride.heartRates.append(.init(time: start + step, beatsPerMinute: 120 + 10 * sin(step / 60)))
        }
        return ride
    }

    private func file(for ride: StravaRideUploadRide) throws -> Data {
        guard let document = StravaRideFileWriter.document(for: ride, format: .tcx, creator: .bicinoOne),
              let file = StravaRideFileWriter.gzip(document) else { throw ProbeError.noFile }
        return file
    }

    // MARK: - Findings, without Strava's numbers

    private func say(_ text: String) {
        print("STRAVA-PROBE [\(scenario)] \(text)")
    }

    private func yesNo(_ value: Int64?) -> String { value == nil ? "no" : "yes" }

    /// How Strava's `external_id` relates to the one that was sent.
    private func echo(sent: String, returned: String?) -> String {
        guard let returned, !returned.isEmpty else { return "missing" }
        if returned == sent { return "as-sent" }
        if returned.hasPrefix(sent) { return "as-sent+\"\(returned.dropFirst(sent.count))\"" }
        return "different"
    }

    /// Strava's wording with every number blanked.
    private func scrub(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "none" }
        var result = ""
        var inNumber = false
        for character in text.prefix(160) {
            if character.isNumber {
                if !inNumber { result.append("#") }
                inNumber = true
            } else {
                result.append(character)
                inNumber = false
            }
        }
        return "\"\(result)\""
    }

    /// For a duplicate answer, which activity it names: one of this test's, or
    /// another one.
    private func duplicateOrText(_ text: String?, _ state: State) -> String {
        guard let text, let duplicate = StravaRideUploadAPI.duplicateActivity(in: text) else {
            return scrub(text)
        }
        guard let id = duplicate.id else { return "duplicate, no activity named" }
        if let upload = state.uploads.first(where: { $0.activityID == id }) {
            return "duplicate of the activity from '\(upload.label)'"
        }
        return "duplicate of an activity this test does not know"
    }

    private func sameActivity(_ activityID: Int64?, _ state: State) -> String {
        guard let activityID else { return "result=no activity" }
        let first = state.uploads.first(where: { $0.label == "first" })?.activityID
        return activityID == first ? "result=the first send's activity" : "result=a new activity"
    }

    private func sayActivityCount(_ state: State) {
        let count = Set(state.uploads.compactMap(\.activityID)).count
        say("test activities on Strava from this test: \(count), named 'Bicino test ride (delete me)'")
    }

    private func describe(_ error: Error) -> String {
        switch error {
        case ProbeError.noState: return "nothing remembered yet: run 'first' before this"
        case ProbeError.noFile: return "the test file could not be built"
        case ProbeError.noUploadID: return "the first send has no upload to ask about"
        case StravaIntegrationClientError.notConnected: return "this phone is not connected to Strava"
        case StravaIntegrationClientError.activityScopeRequired, StravaIntegrationClientError.scopeRequired:
            return "upload is not allowed yet: turn on Upload rides to Strava and sign in"
        case StravaIntegrationClientError.activityUploadUnavailable:
            return "Bicino's server does not offer upload to this app"
        case StravaRideUploadTransportError.notSent: return "nothing left the phone (no connection)"
        case StravaRideUploadTransportError.noAnswer: return "no answer from Strava"
        default: return "\(type(of: error))"
        }
    }

    // MARK: - Files on this phone

    private static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "StravaUploadProbe", directoryHint: .isDirectory)
    }

    private func loadState() -> State? {
        guard let data = try? Data(contentsOf: Self.folder.appending(path: "state.json")) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    private func save(_ state: State) {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: Self.folder.appending(path: "state.json"), options: .atomic)
        }
    }

    private func remember(_ answer: Answer, as label: String, in state: inout State) {
        guard let uploadID = answer.uploadID else { return }
        state.uploads.append(.init(label: label, uploadID: uploadID, activityID: answer.activityID, sentAt: Date()))
        save(state)
    }

    private func update(_ answer: Answer, uploadID: Int64, in state: inout State) {
        guard let index = state.uploads.firstIndex(where: { $0.uploadID == uploadID }) else { return }
        state.uploads[index].activityID = answer.activityID ?? state.uploads[index].activityID
        save(state)
    }

    /// Strava's full answer, kept on this phone only.
    private func keep(kind: String, _ response: StravaRideUploadResponse) {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let text = String(data: response.body, encoding: .utf8) ?? ""
        let line = "\(Date().ISO8601Format()) [\(scenario)] \(kind) http=\(response.status) \(text)\n"
        let url = Self.folder.appending(path: "answers.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url, options: .atomic)
        }
    }
}
#endif
