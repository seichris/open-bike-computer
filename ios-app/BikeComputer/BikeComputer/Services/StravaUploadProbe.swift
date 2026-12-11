#if DEBUG
import CryptoKit
import Foundation

/// The upload plan's "Strava test" (docs/plans/strava-ride-upload-plan.md).
/// Debug builds only, built from a branch and never merged.
///
/// Started with `--strava-upload-probe=<case>`. Started alone, a case is dry:
/// it prints what it would send and what counts as a pass, and contacts
/// nobody. It runs for real only with `--strava-upload-probe-approved=<case>`
/// as well, which is added after the account's owner agreed to that case.
///
/// The first live case sends one ride and stops. Nothing else is sent until
/// the owner has seen on strava.com that the ride is Only You. The app's own
/// upload code is switched off in this build
/// (`StravaRideUploadTransport.probeBuildSendsNoRides`), so only the made-up
/// rides below can reach Strava.
///
/// The console gets result lines without Strava's numbers, without the token
/// and without anything about the account. Of Strava's wording only words
/// from a fixed list are printed. Strava's full answers to uploads and status
/// reads stay in a file inside the app's own folder on this phone, left out
/// of backups, for seven days at most. Answers that list or describe
/// activities are not kept.
@MainActor
final class StravaUploadProbe {
    static let argumentPrefix = "--strava-upload-probe="
    static let approvalPrefix = "--strava-upload-probe-approved="
    private static var running: StravaUploadProbe?

    static func startIfRequested(client: StravaIntegrationClient, reader: StravaRideHealthReader) {
        // At every launch of this build, asked for or not.
        expireOldFiles()
        let arguments = ProcessInfo.processInfo.arguments
        guard let argument = arguments.first(where: { $0.hasPrefix(argumentPrefix) }) else { return }
        let approval = arguments.first(where: { $0.hasPrefix(approvalPrefix) })
        let probe = StravaUploadProbe(client: client, reader: reader)
        running = probe
        Task {
            await probe.run(
                String(argument.dropFirst(argumentPrefix.count)),
                approvedFor: approval.map { String($0.dropFirst(approvalPrefix.count)) }
            )
        }
    }

    // MARK: - The cases

    private struct Case {
        var id: String
        var name: String
        var part: Int
        var sends: String
        var pass: String
    }

    private static let cases: [Case] = [
        Case(id: "T1", name: "only-you", part: 1, sends: "ride A, once",
             pass: "activity created; external_id comes back with the sent UUID; usage headers for both "
                + "windows; then the owner sees it as Only You with device Bicino One"),
        Case(id: "T1", name: "only-you-confirmed", part: 1, sends: "nothing; contacts nobody",
             pass: "records that the owner saw ride A as Only You, which lets the other cases send"),
        Case(id: "T2", name: "same-again", part: 1, sends: "ride A again, once",
             pass: "no new activity, and the answer names ride A's activity as the duplicate"),
        Case(id: "T3", name: "twice-at-once", part: 1, sends: "ride C twice, at the same moment",
             pass: "both sends get a final answer and there is exactly one activity"),
        Case(id: "T4", name: "heart-rate-only", part: 1, sends: "ride E: heart rate, no positions",
             pass: "activity created; then the owner sees a ride without a map, with heart rate"),
        Case(id: "T4b", name: "map-after", part: 1, sends: "ride E again, now with positions",
             pass: "no right answer: refused as a duplicate of ride E, or accepted as a second activity"),
        Case(id: "T5", name: "same-time", part: 1, sends: "ride D: another track at ride A's time",
             pass: "no right answer: accepted, or refused as a duplicate and of which test ride"),
        Case(id: "T6", name: "after-delete", part: 1,
             sends: "one status read, then ride A again; run after ride A's activity was deleted",
             pass: "ride A's upload status says the created activity was deleted"),
        Case(id: "T6b", name: "after-delete-settled", part: 1,
             sends: "one status read, then ride A again; only once ride A's upload status says deleted",
             pass: "no right answer: the same file becomes a new activity, or is still refused as a duplicate"),
        Case(id: "T7", name: "status", part: 1, sends: "nothing; one status read per remembered upload",
             pass: "every upload status still answers (run after 1 h, 1 d, 3 d and 6 d)"),
        Case(id: "T8", name: "second-phone", part: 1,
             sends: "nothing; holds one token for 8 minutes, 17 status reads",
             pass: "no right answer: the permissions the server reports before and after, and whether "
                + "the held token and the server's next token still work"),
        Case(id: "T8", name: "second-phone-later", part: 1, sends: "nothing; one status read",
             pass: "no right answer: whether the token the server refreshed still works"),
        Case(id: "T9", name: "health-ids", part: 1,
             sends: "nothing to Strava; reads the newest Bicino rides from Health",
             pass: "the owner compares: the same ride shows the same UUID fingerprint on both phones"),
        Case(id: "T11", name: "lost-receipt", part: 2, sends: "ride F, once",
             pass: "a list read finds the ride by external_id and its row carries the hidden upload ID"),
        Case(id: "T12", name: "lost-receipt-deleted", part: 2,
             sends: "ride G, once; run again after its activity was deleted",
             pass: "the search finds nothing, the upload status says deleted, nothing is sent again"),
        Case(id: "T13", name: "verify", part: 2, sends: "nothing; reads test activities A and E",
             pass: "ride A is Only You with the sent external_id; ride E has heart rate and no map; "
                + "device name Bicino One"),
        Case(id: "-", name: "forget", part: 1, sends: "nothing; contacts nobody",
             pass: "removes what this phone remembers of the test"),
    ]

    // MARK: - What is remembered between runs

    private struct State: Codable {
        struct Upload: Codable {
            var label: String
            var ride: String
            var uploadID: Int64
            var activityID: Int64?
            var sentAt: Date
        }

        var rideA = UUID()
        var rideC = UUID()
        var rideD = UUID()
        var rideE = UUID()
        var rideF = UUID()
        var rideG = UUID()
        var start: Date
        var createdAt = Date()
        var onlyYouConfirmed = false
        var heldTokenExpiry: Date?
        /// Every send that was started, written down before a byte leaves.
        var attempts: [String] = []
        var uploads: [Upload] = []

        /// The newest activity of a test ride.
        func activity(of ride: String) -> Int64? {
            uploads.last(where: { $0.ride == ride && $0.activityID != nil })?.activityID
        }

        func isTestActivity(_ id: Int64) -> String? {
            uploads.first(where: { $0.activityID == id })?.ride
        }
    }

    /// One answer from Strava, reduced to what the cases look at.
    private struct Answer {
        var http: Int
        var uploadID: Int64?
        var externalID: String?
        /// The upload's own `error` field.
        var error: String?
        /// Strava's words for a request it turned down.
        var refusal: String?
        var status: String?
        var activityID: Int64?
        var json: Any?
        /// "both" when Strava gave usage and limit for both windows.
        var overallHeaders: String
        var readHeaders: String

        /// "Deleted", in either field, whatever the escaping.
        var saysDeleted: Bool {
            [status, error].compactMap { $0 }.contains {
                StravaUploadProbe.unescaped($0).range(of: "has been deleted", options: .caseInsensitive) != nil
            }
        }

        /// The answer to a post, not to a read.
        var isPost = false

        /// 401, 403 or 429: Strava turned the request away and took nothing.
        var tookNothing: Bool { [401, 403, 429].contains(http) }
        /// Strava turned the file itself down, for good.
        var refusedFile: Bool {
            isPost && (400..<500).contains(http) && !tookNothing && uploadID == nil && error == nil
        }
        /// Strava has finished with this send: an activity, an error, or a
        /// file it refused. A 5xx or a read that failed is not final.
        var isFinal: Bool { activityID != nil || error != nil || refusedFile }
    }

    private enum ProbeError: Error {
        case noState
        case noFile
        case missing(String)
    }

    private enum Result: String {
        case pass = "PASS"
        case fail = "FAIL"
        case info = "INFO"
        case blocked = "BLOCKED"
        case needsOwner = "NEEDS-CHRIS"
        /// Strava had not finished, or an answer was lost.
        case undecided = "UNDECIDED"
    }

    private let client: StravaIntegrationClient
    private let reader: StravaRideHealthReader
    private let session = StravaRideUploadTransport.makeSession()
    private var tag = ""

    private init(client: StravaIntegrationClient, reader: StravaRideHealthReader) {
        self.client = client
        self.reader = reader
    }

    // MARK: - Running

    private func run(_ name: String, approvedFor approval: String?) async {
        tag = name
        // The app's own start-up comes first.
        try? await Task.sleep(for: .seconds(4))
        if name == "plan" {
            for item in Self.cases { sayDry(item) }
            say("not run live: a real 429 (it would use up the app's shared limit)")
            say("run 'forget' at the end of each part, before another Bicino Dev build is installed: only "
                + "this build removes Strava's answers from the phone")
            return
        }
        guard let item = Self.cases.first(where: { $0.name == name }) else {
            say("unknown case. Start with 'plan' to list them")
            return
        }
        tag = "\(item.id) \(item.name)"
        guard approval == name else {
            sayDry(item)
            say("dry run: nothing was sent and nobody was contacted")
            return
        }
        if name != "forget", Self.recordsAreUnreadable {
            result(.blocked, "the test's records on this phone cannot be read, so nothing is sent. Delete the "
                + "test rides on strava.com, then run 'forget'")
            return
        }
        say("start, live")
        do {
            switch name {
            case "only-you": try await onlyYou()
            case "only-you-confirmed": try onlyYouConfirmed()
            case "same-again": try await sameAgain()
            case "twice-at-once": try await twiceAtOnce()
            case "heart-rate-only": try await heartRateOnly()
            case "map-after": try await mapAfter()
            case "same-time": try await sameTime()
            case "after-delete": try await afterDelete()
            case "after-delete-settled": try await afterDeleteSettled()
            case "status": try await status()
            case "second-phone": try await secondPhone()
            case "second-phone-later": try await secondPhoneLater()
            case "health-ids": try await healthIDs()
            case "lost-receipt": try await lostReceipt()
            case "lost-receipt-deleted": try await lostReceiptDeleted()
            case "verify": try await verify()
            case "forget": forget()
            default: break
            }
        } catch {
            result(.blocked, describe(error))
        }
        say("end")
    }

    /// T1. One ride, then stop until the owner has looked at it.
    private func onlyYou() async throws {
        // A run that never got a byte out may start again, with the same ride.
        var state = loadState() ?? State(start: Self.nightStart())
        guard !state.attempts.contains("first") else {
            result(.blocked, "already run. 'status' shows what became of it; 'forget' starts over, and earlier "
                + "test rides stay on Strava until they are deleted there")
            return
        }
        let token = try await client.rideUploadToken()
        let sent = StravaRideUploadAPI.externalID(for: state.rideA)
        guard let posted = await send(
            "first", ride: "A", file: try file(for: rideA(state)), rideID: state.rideA, token: token, state: &state
        ) else { return }
        say("answer to the post: http=\(posted.http) upload_id=\(yesNo(posted.uploadID)) "
            + "external_id=\(echo(sent: sent, returned: posted.externalID)) status=\(scrub(posted.status)) "
            + "error=\(errorText(posted, state)) "
            + "usage_headers=overall:\(posted.overallHeaders),read:\(posted.readHeaders)")
        guard let uploadID = posted.uploadID else {
            noUpload(posted, state)
            return
        }
        let done = try await poll(uploadID, token: token, kind: "A")
        update(done.answer, uploadID: uploadID, in: &state)
        say("upload status: activity=\(yesNo(done.answer.activityID)) after \(done.seconds)s and "
            + "\(done.reads) reads, external_id=\(echo(sent: sent, returned: done.answer.externalID)) "
            + "\(outcome(done.answer, state)) "
            + "usage_headers=overall:\(done.answer.overallHeaders),read:\(done.answer.readHeaders)")
        guard done.answer.isFinal else {
            result(.undecided, "\(pending(done.answer)). Once 'status' shows an activity, look at strava.com "
                + "and run 'only-you-confirmed'")
            return
        }
        var missing: [String] = []
        if done.answer.activityID == nil { missing.append("no activity was created") }
        let echoes = [posted.externalID, done.answer.externalID].map { echo(sent: sent, returned: $0) }
        if !echoes.contains(where: { $0.hasPrefix("as-sent") || $0.hasPrefix("contains") }) {
            missing.append("external_id did not come back")
        }
        if posted.overallHeaders != "both" || done.answer.readHeaders != "both" {
            missing.append("usage headers incomplete")
        }
        if missing.isEmpty {
            result(.needsOwner, "automatic checks passed. On strava.com, is 'Bicino test ride (delete me)' "
                + "Only You, with device Bicino One? If so, run 'only-you-confirmed'")
        } else {
            result(.fail, missing.joined(separator: "; "))
        }
    }

    private func onlyYouConfirmed() throws {
        guard var state = loadState() else { throw ProbeError.noState }
        guard state.activity(of: "A") != nil else {
            throw ProbeError.missing("ride A has no activity yet: run 'status' first")
        }
        state.onlyYouConfirmed = true
        save(state)
        result(.pass, "recorded: the owner saw ride A as Only You. The other cases may send now")
    }

    /// T2. The same file once more, after the first is done.
    private func sameAgain() async throws {
        var state = try sendingState(for: "same-again")
        guard let first = state.activity(of: "A") else { throw ProbeError.missing("ride A has no activity yet") }
        let token = try await client.rideUploadToken()
        guard let posted = await send(
            "same-again", ride: "A", file: try file(for: rideA(state)), rideID: state.rideA, token: token,
            state: &state
        ) else { return }
        let settled = try await settle(posted, token: token, kind: "A again", state: &state)
        let final = settled.answer
        say("answer came in the \(settled.place): \(outcome(final, state)) text_form=\(textForm(final.error))")
        if let activity = final.activityID, activity != first {
            result(.fail, "a second activity was created from the same file; it needs deleting")
        } else if final.activityID == first {
            result(.pass, "no new activity: Strava answered with ride A's own activity")
        } else if duplicateTarget(final.error, state).hasPrefix("ride A") {
            result(.pass, "no new activity: duplicate of ride A's activity, in the \(settled.place)")
        } else if final.error.map({ StravaRideUploadAPI.duplicateActivity(in: Self.unescaped($0)) != nil }) == true {
            result(.fail, "a duplicate answer that does not name ride A's activity")
        } else if final.isFinal {
            result(.fail, "Strava's final answer is neither an activity nor a duplicate")
        } else {
            result(.undecided, pending(final))
        }
    }

    /// T3. One file twice at the same moment.
    private func twiceAtOnce() async throws {
        var state = try sendingState(for: "twice-left")
        let token = try await client.rideUploadToken()
        let payload = try self.file(
            for: self.ride(id: state.rideC, start: state.start + 3_600, shift: 0.01, radius: 500)
        )
        let rideC = state.rideC
        state.attempts += ["twice-left", "twice-right"]
        save(state)
        async let left = postOrNil(payload, rideID: rideC, token: token, kind: "C left")
        async let right = postOrNil(payload, rideID: rideC, token: token, kind: "C right")
        let answers = await [left, right]
        var activities = Set<Int64>()
        var finals = 0
        for (index, posted) in answers.enumerated() {
            let label = index == 0 ? "twice-left" : "twice-right"
            guard let posted else {
                say("\(label): no answer to the post (it was lost, or nothing left the phone)")
                continue
            }
            remember(posted, as: label, ride: "C", in: &state)
            let final = try await settle(posted, token: token, kind: label, state: &state).answer
            if final.isFinal { finals += 1 }
            if let activity = final.activityID { activities.insert(activity) }
            say("\(label): post http=\(posted.http) upload_id=\(yesNo(posted.uploadID)) "
                + "activity=\(yesNo(final.activityID)) final=\(final.isFinal ? "yes" : "no") "
                + "took_nothing=\(posted.tookNothing ? "yes" : "no") \(outcome(final, state))")
        }
        if activities.count > 1 {
            result(.fail, "\(activities.count) activities from one file; the extra one needs deleting")
        } else if finals < 2 {
            result(.undecided, "only \(finals) of 2 sends have a final answer. If both have an upload, run "
                + "'status' later; otherwise look at strava.com for a second test ride at that time")
        } else if activities.count == 1 {
            result(.pass, "both sends are final and there is exactly one activity")
        } else {
            result(.fail, "both sends are final and there is no activity")
        }
    }

    /// T4. A ride with heart rate and no positions.
    private func heartRateOnly() async throws {
        var state = try sendingState(for: "heart-rate-only")
        let token = try await client.rideUploadToken()
        var noRoute = self.ride(id: state.rideE, start: state.start + 2 * 3_600, shift: 0, radius: 600)
        noRoute.locations = []
        guard let posted = await send(
            "heart-rate-only", ride: "E", file: try self.file(for: noRoute), rideID: state.rideE, token: token,
            state: &state
        ) else { return }
        let final = try await settle(posted, token: token, kind: "E", state: &state).answer
        say("post http=\(posted.http) activity=\(yesNo(final.activityID)) \(outcome(final, state))")
        if final.activityID != nil {
            result(.needsOwner, "Strava created an activity. On strava.com, does the newest 'Bicino test ride "
                + "(delete me)' show no map, and heart rate? Is it shown as an indoor or stationary ride?")
        } else if final.isFinal {
            result(.fail, "Strava did not make an activity from a file without positions")
        } else {
            result(.undecided, pending(final))
        }
    }

    /// T4b. The same ride again, now with its positions.
    private func mapAfter() async throws {
        var state = try sendingState(for: "map-after")
        guard let before = state.activity(of: "E") else {
            throw ProbeError.missing("ride E has no activity yet: run 'heart-rate-only' first")
        }
        let token = try await client.rideUploadToken()
        let withRoute = self.ride(id: state.rideE, start: state.start + 2 * 3_600, shift: 0, radius: 600)
        guard let posted = await send(
            "map-after", ride: "E", file: try self.file(for: withRoute), rideID: state.rideE, token: token,
            state: &state
        ) else { return }
        let final = try await settle(posted, token: token, kind: "E with map", state: &state).answer
        if let activity = final.activityID, activity != before {
            result(.info, "accepted: the fuller file became a second activity; it needs deleting")
        } else if final.isFinal {
            result(.info, "not accepted: \(outcome(final, state))")
        } else {
            result(.undecided, pending(final))
        }
    }

    /// T5. Another ride at ride A's time, as if from another app.
    private func sameTime() async throws {
        var state = try sendingState(for: "same-time")
        let token = try await client.rideUploadToken()
        let payload = try self.file(
            for: self.ride(id: state.rideD, start: state.start, shift: 0.02, radius: 400)
        )
        guard let posted = await send(
            "same-time", ride: "D", file: payload, rideID: state.rideD, token: token, state: &state
        ) else { return }
        let final = try await settle(posted, token: token, kind: "D", state: &state).answer
        if final.activityID != nil {
            result(.info, "accepted: Strava made a second activity at the same time; it needs deleting")
        } else if final.isFinal {
            result(.info, "not accepted: \(outcome(final, state))")
        } else {
            result(.undecided, pending(final))
        }
    }

    /// T6. After ride A's activity was deleted on strava.com.
    private func afterDelete() async throws {
        var state = try sendingState(for: "after-delete")
        guard let first = state.uploads.first(where: { $0.label == "first" }) else {
            throw ProbeError.missing("ride A was never sent")
        }
        let token = try await client.rideUploadToken()
        let now = try await read(first.uploadID, token: token, kind: "A after delete")
        say("upload status of ride A: \(outcome(now, state)) activity_in_answer=\(yesNo(now.activityID))")
        guard now.http == 200 else {
            // Not an answer about the upload. Nothing is sent, so the case
            // can run again.
            result(.blocked, "the upload status could not be read (http \(now.http)): run the case again later")
            return
        }
        if now.saysDeleted {
            result(.pass, "the upload status says the created activity was deleted")
        } else {
            result(.fail, "the upload status does not say deleted, although this case is run after the deletion")
        }
        // Sent in both cases: what Strava does with the file now is the
        // second thing the plan needs to know.
        guard let posted = await send(
            "after-delete", ride: "A", file: try file(for: rideA(state)), rideID: state.rideA, token: token,
            state: &state
        ) else { return }
        let before = first.activityID
        let final = try await settle(posted, token: token, kind: "A after delete", state: &state).answer
        if let activity = final.activityID, activity != before {
            result(.info, "the same file became a new activity after the deletion; it needs deleting")
        } else if final.isFinal {
            result(.info, "the same file was not accepted after the deletion: \(outcome(final, state))")
        } else {
            result(.undecided, pending(final))
        }
    }

    /// T6b. Ride A once more, once Strava's own upload status says that its
    /// activity is deleted. For a T6 that ran while the activity still existed.
    private func afterDeleteSettled() async throws {
        var state = try sendingState(for: "after-delete-settled")
        guard let first = state.uploads.first(where: { $0.label == "first" }) else {
            throw ProbeError.missing("ride A was never sent")
        }
        let token = try await client.rideUploadToken()
        let now = try await read(first.uploadID, token: token, kind: "A settled")
        say("upload status of ride A: \(outcome(now, state)) says_deleted=\(now.saysDeleted ? "yes" : "no")")
        guard now.http == 200, now.saysDeleted else {
            // Nothing is sent, so the case can run again.
            result(.blocked, "ride A's upload status does not say deleted (http \(now.http)): delete ride A on "
                + "strava.com, or run the case again later")
            return
        }
        guard let posted = await send(
            "after-delete-settled", ride: "A", file: try file(for: rideA(state)), rideID: state.rideA,
            token: token, state: &state
        ) else { return }
        let final = try await settle(posted, token: token, kind: "A settled", state: &state).answer
        if final.activityID != nil {
            result(.info, "accepted: the same file became a new activity after the deletion; it needs deleting")
        } else if final.isFinal {
            result(.info, "not accepted after the deletion: \(outcome(final, state))")
        } else {
            result(.undecided, pending(final))
        }
    }

    /// T7. What each upload status says now. Also picks up uploads that
    /// Strava had not finished when their case ran.
    private func status() async throws {
        guard var state = loadState() else { throw ProbeError.noState }
        guard !state.uploads.isEmpty else { throw ProbeError.missing("no upload is remembered") }
        let token = try await client.rideUploadToken()
        let hours = Int(Date().timeIntervalSince(state.createdAt) / 3_600)
        var answering = 0
        var gone = 0
        for upload in state.uploads {
            let answer = try await read(upload.uploadID, token: token, kind: "status")
            if answer.http == 200 { answering += 1 }
            // Only "not there" says Strava no longer keeps the status. A
            // refused or failed read says nothing about it.
            if answer.http == 404 || answer.http == 410 { gone += 1 }
            update(answer, uploadID: upload.uploadID, in: &state)
            say("'\(upload.label)' \(hours) h after the first send: \(outcome(answer, state)) "
                + "activity=\(yesNo(answer.activityID)) final=\(answer.isFinal ? "yes" : "no") "
                + "says_deleted=\(answer.saysDeleted ? "yes" : "no")")
        }
        let lost = state.attempts.filter { label in !state.uploads.contains { $0.label == label } }
        if !lost.isEmpty {
            say("sends without a remembered upload, which this case cannot see: \(lost.joined(separator: ", "))")
        }
        if answering == state.uploads.count {
            result(.pass, "all \(answering) upload statuses still answer after \(hours) h")
        } else if gone > 0 {
            result(.fail, "\(gone) of \(state.uploads.count) upload statuses are gone after \(hours) h")
        } else {
            result(.undecided, "\(state.uploads.count - answering) of \(state.uploads.count) reads were refused "
                + "or failed, which says nothing about the uploads: run again later")
        }
    }

    /// What Bicino's server says about this phone's Strava connection. Scope
    /// names are Bicino's own report; the time is only compared.
    private func connection() async -> (text: String, connectedAt: Date?) {
        guard let status = try? await client.connectionStatus() else { return ("unreadable", nil) }
        let scopes = status.grantedScopes.sorted().joined(separator: "+")
        return (
            "connected=\(status.connected ? "yes" : "no") can_upload=\(status.canUploadActivities ? "yes" : "no") "
                + "scopes=\(scopes.isEmpty ? "none" : scopes)",
            status.connectedAt
        )
    }

    /// T8. Keeps one token for eight minutes and asks Strava with it every
    /// half minute, while a second phone signs in for routes only.
    private func secondPhone() async throws {
        guard var state = loadState() else { throw ProbeError.noState }
        guard let uploadID = state.uploads.first?.uploadID else { throw ProbeError.missing("no upload is remembered") }
        let before = await connection()
        say("server before: \(before.text)")
        let token = try await client.rideUploadToken()
        state.heldTokenExpiry = token.expiresAt
        save(state)
        say("holding one token for eight minutes: sign in on the second phone now, for routes only")
        var last: Int?
        for round in 0..<16 {
            let answer = try await read(uploadID, token: token, kind: "held token")
            if answer.http != last {
                say("held token after \(round * 30)s: http=\(answer.http) refusal=\(scrub(answer.refusal))")
                last = answer.http
            }
            try await Task.sleep(for: .seconds(30))
        }
        let after = await connection()
        say("server after: \(after.text)")
        result(.info, "sign-in seen by the server: "
            + "\(before.connectedAt != after.connectedAt || before.text != after.text ? "yes" : "no change reported")")
        result(.info, "held token at the end: \(last == 200 ? "still works" : "refused (http \(last ?? 0))")")
        do {
            let fresh = try await client.rideUploadToken()
            let answer = try await read(uploadID, token: fresh, kind: "next token")
            result(.info, "the server's next token: \(answer.http == 200 ? "works" : "refused (http \(answer.http))"), "
                + "newer_than_held=\(fresh.expiresAt > token.expiresAt.addingTimeInterval(60) ? "yes" : "no")")
        } catch {
            result(.info, "the server gave no next token: \(describe(error))")
        }
    }

    /// T8, later: the token the server has refreshed since.
    private func secondPhoneLater() async throws {
        guard let state = loadState() else { throw ProbeError.noState }
        guard let uploadID = state.uploads.first?.uploadID, let held = state.heldTokenExpiry else {
            throw ProbeError.missing("'second-phone' has not run")
        }
        guard Date() > held else {
            result(.blocked, "the held token has not expired yet, so the server has not refreshed")
            return
        }
        let now = await connection()
        say("server now: \(now.text)")
        do {
            let fresh = try await client.rideUploadToken()
            let answer = try await read(uploadID, token: fresh, kind: "refreshed token")
            result(.info, "the refreshed token: \(answer.http == 200 ? "works" : "refused (http \(answer.http))")")
        } catch {
            result(.info, "the server gave no token: \(describe(error))")
        }
    }

    /// T9. Fingerprints of the newest rides, to compare between two phones.
    private func healthIDs() async throws {
        let rides = try await reader.candidates(endingFrom: Date().addingTimeInterval(-30 * 24 * 3_600))
            .sorted { $0.endDate > $1.endDate }
            .prefix(5)
        guard !rides.isEmpty else {
            result(.blocked, "Health shows no Bicino ride of the last 30 days on this phone")
            return
        }
        for (index, ride) in rides.enumerated() {
            let start = Int(ride.startDate.timeIntervalSince1970.rounded())
            let end = Int(ride.endDate.timeIntervalSince1970.rounded())
            say("ride \(index + 1): time=\(fingerprint("\(start)-\(end)")) "
                + "uuid=\(fingerprint(ride.workoutID.uuidString.lowercased()))")
        }
        result(.needsOwner, "compare with the other phone's lines: the same time fingerprint should carry the "
            + "same uuid fingerprint")
    }

    /// T11. A send whose answer is treated as lost: can a list read find it?
    /// The first run sends the ride and searches for two minutes. Every
    /// later run only searches again, and never sends.
    private func lostReceipt() async throws {
        guard var state = loadState() else { throw ProbeError.noState }
        guard state.onlyYouConfirmed else {
            throw ProbeError.missing("ride A is not confirmed as Only You yet: nothing else may be sent")
        }
        let token = try await client.rideUploadToken()
        guard try await canReadActivities(token) else { return }
        let start = state.start + 3 * 3_600
        var waits = [0]
        if !state.attempts.contains("lost-receipt") {
            guard let posted = await send(
                "lost-receipt", ride: "F",
                file: try self.file(for: self.ride(id: state.rideF, start: start, shift: 0.03, radius: 450)),
                rideID: state.rideF, token: token, state: &state
            ) else { return }
            guard posted.uploadID != nil else {
                noUpload(posted, state)
                return
            }
            waits = [2, 3, 5, 10, 20, 40, 60]
        }
        guard let upload = state.uploads.first(where: { $0.label == "lost-receipt" }) else {
            throw ProbeError.missing("ride F's upload is not remembered: its answer was lost")
        }
        // From here the search behaves as if the post's answer never arrived:
        // the upload ID is used only to check what the search found.
        var row: (uploadID: Int64?, activityID: Int64?)?
        var ready = upload.activityID != nil
        for wait in waits {
            try await Task.sleep(for: .seconds(wait))
            if !ready {
                let now = try await read(upload.uploadID, token: token, kind: "F status")
                update(now, uploadID: upload.uploadID, in: &state)
                ready = now.activityID != nil
            }
            row = try await searchList(for: state.rideF, around: start, token: token)
            if row != nil { break }
        }
        let minutes = Int(Date().timeIntervalSince(upload.sentAt) / 60)
        say("minutes_since_send=\(minutes) ready_in_status=\(ready ? "yes" : "no") "
            + "found_in_list=\(row == nil ? "no" : "yes") row_has_upload_id=\(row?.uploadID == nil ? "no" : "yes")")
        if let row, row.uploadID == upload.uploadID {
            result(.pass, "the list read found the ride by its external_id, with the hidden upload ID, "
                + "\(minutes) min after the send")
        } else if row != nil {
            result(.fail, "found by external_id, but the row does not carry the upload ID")
        } else if minutes >= 6 * 60 {
            result(.fail, "not in the list six hours after the send (an Only You ride is listed only with "
                + "the permission to read private activities)")
        } else {
            result(.undecided, "not in the list \(minutes) min after the send. Run this case again later: it "
                + "only searches, and fails only after six hours")
        }
    }

    /// T12. A ride deleted before it is searched for. The first run sends
    /// it; every later run only searches, and never sends.
    private func lostReceiptDeleted() async throws {
        guard var state = loadState() else { throw ProbeError.noState }
        guard state.onlyYouConfirmed else {
            throw ProbeError.missing("ride A is not confirmed as Only You yet: nothing else may be sent")
        }
        let token = try await client.rideUploadToken()
        guard try await canReadActivities(token) else { return }
        let start = state.start + 4 * 3_600
        if !state.attempts.contains("lost-receipt-deleted") {
            guard let posted = await send(
                "lost-receipt-deleted", ride: "G",
                file: try self.file(for: self.ride(id: state.rideG, start: start, shift: 0.04, radius: 550)),
                rideID: state.rideG, token: token, state: &state
            ) else { return }
            let final = try await settle(posted, token: token, kind: "G", state: &state).answer
            if final.activityID != nil {
                result(.needsOwner, "delete the newest 'Bicino test ride (delete me)' on strava.com, then run "
                    + "this case again")
            } else if final.isFinal {
                result(.fail, "Strava made no activity to delete: \(outcome(final, state))")
            } else {
                result(.undecided, "\(pending(final)). Once 'status' shows an activity, delete it on strava.com "
                    + "and run this case again")
            }
            return
        }
        guard let upload = state.uploads.first(where: { $0.label == "lost-receipt-deleted" }) else {
            throw ProbeError.missing("ride G's upload is not remembered: its answer was lost")
        }
        let row = try await searchList(for: state.rideG, around: start, token: token)
        let now = try await read(upload.uploadID, token: token, kind: "G status")
        say("found_in_list=\(row == nil ? "no" : "yes") upload_status_says_deleted=\(now.saysDeleted ? "yes" : "no") "
            + "\(outcome(now, state))")
        if row != nil {
            result(.fail, "the ride is still in the list. Delete it on strava.com and run this case again")
        } else if now.http != 200 {
            result(.undecided, "the upload status could not be read (http \(now.http)): run this case again later")
        } else if now.saysDeleted {
            result(.pass, "the search finds nothing and the upload status says deleted; nothing was sent again")
        } else {
            result(.fail, "the search finds nothing, and the upload status does not say deleted")
        }
    }

    /// T13. Reads test activities A and E back. Ride E is the activity made
    /// by 'heart-rate-only', whatever was sent for it afterwards.
    private func verify() async throws {
        guard let state = loadState() else { throw ProbeError.noState }
        let token = try await client.rideUploadToken()
        guard try await canReadActivities(token) else { return }
        var failures: [String] = []
        var unknown: [String] = []
        let activities = [
            ("A", state.rideA, true, state.activity(of: "A")),
            ("E", state.rideE, false, state.uploads.first(where: { $0.label == "heart-rate-only" })?.activityID),
        ]
        for (name, rideID, wantsMap, stored) in activities {
            guard let activity = stored else {
                failures.append("ride \(name) has no activity")
                continue
            }
            let answer = try await get("activities/\(activity)", token: token, kind: "activity \(name)")
            guard answer.http == 200, let fields = answer.json as? [String: Any] else {
                failures.append("ride \(name) could not be read (http \(answer.http)); deleted rides cannot")
                continue
            }
            let visibility = fields["visibility"] as? String
            let isPrivate = fields["private"] as? Bool
            let heartRate = fields["has_heartrate"] as? Bool ?? false
            let polyline = ((fields["map"] as? [String: Any])?["summary_polyline"] as? String) ?? ""
            let device = fields["device_name"] as? String ?? ""
            let externalID = (fields["external_id"] as? String ?? "").lowercased()
            let trainer = fields["trainer"] as? Bool
            let known: Set<String> = ["everyone", "followers_only", "only_me"]
            let shown: String = visibility.flatMap { known.contains($0) ? $0 : nil } ?? "other-or-missing"
            say("ride \(name): visibility=\(shown) private=\(isPrivate.map { $0 ? "yes" : "no" } ?? "missing") "
                + "external_id_has_uuid=\(externalID.contains(rideID.uuidString.lowercased()) ? "yes" : "no") "
                + "has_heartrate=\(heartRate ? "yes" : "no") map=\(polyline.isEmpty ? "none" : "yes") "
                + "trainer=\(trainer.map { $0 ? "yes" : "no" } ?? "missing") "
                + "device_is_bicino_one=\(device == "Bicino One" ? "yes" : "no")")
            if let visibility {
                if visibility != "only_me" { failures.append("ride \(name) is not Only You") }
            } else if let isPrivate {
                if !isPrivate { failures.append("ride \(name) is not private") }
            } else {
                unknown.append("ride \(name): Strava's answer says nothing about who can see it")
            }
            if !externalID.contains(rideID.uuidString.lowercased()) {
                failures.append("ride \(name) does not carry the external_id that was sent")
            }
            if device != "Bicino One" { failures.append("ride \(name) does not show Bicino One") }
            if polyline.isEmpty == wantsMap { failures.append("ride \(name): map \(wantsMap ? "missing" : "present")") }
            if !heartRate { failures.append("ride \(name) has no heart rate") }
        }
        if !failures.isEmpty {
            result(.fail, failures.joined(separator: "; "))
        } else if !unknown.isEmpty {
            result(.undecided, unknown.joined(separator: "; "))
        } else {
            result(.pass, "rides A and E read back as expected")
        }
    }

    private func forget() {
        try? FileManager.default.removeItem(at: Self.folder)
        result(.pass, "forgot the remembered uploads and Strava's answers on this phone")
    }

    // MARK: - Sending one file

    /// Posts one file. The attempt is written down before any byte leaves,
    /// so a lost answer can never lead to the same ride being sent again by
    /// a second run. Returns nil, with its result line, when the case cannot
    /// go on: nothing left the phone, Strava refused the request and took
    /// nothing, or no answer came.
    private func send(
        _ label: String, ride rideName: String, file: Data, rideID: UUID, token: StravaRideUploadToken,
        state: inout State
    ) async -> Answer? {
        state.attempts.append(label)
        save(state)
        do {
            let posted = try await post(file, rideID: rideID, token: token, kind: label)
            if posted.tookNothing {
                // 401, 403 or 429: Strava says itself that it took nothing,
                // so the case may run again.
                state.attempts.removeAll { $0 == label }
                save(state)
                result(.blocked, "Strava refused the request and took nothing (http \(posted.http), "
                    + "\(scrub(posted.refusal))): run the case again later")
                return nil
            }
            remember(posted, as: label, ride: rideName, in: &state)
            return posted
        } catch StravaRideUploadTransportError.notSent {
            // Nothing left the phone, so the case may run again.
            state.attempts.removeAll { $0 == label }
            save(state)
            result(.blocked, "nothing left the phone (no connection): run the case again")
            return nil
        } catch {
            result(.undecided, "the answer to the post was lost. This send is not repeated: look at strava.com "
                + "for a test ride at that time")
            return nil
        }
    }

    private func postOrNil(
        _ file: Data, rideID: UUID, token: StravaRideUploadToken, kind: String
    ) async -> Answer? {
        try? await post(file, rideID: rideID, token: token, kind: kind)
    }

    /// Follows an accepted upload until Strava is done with it, or the few
    /// reads are used up. `place` says where the final answer came.
    private func settle(
        _ posted: Answer, token: StravaRideUploadToken, kind: String, state: inout State
    ) async throws -> (answer: Answer, place: String) {
        guard let uploadID = posted.uploadID, !posted.isFinal else { return (posted, "post") }
        let done = try await poll(uploadID, token: token, kind: kind)
        update(done.answer, uploadID: uploadID, in: &state)
        return (done.answer, "status")
    }

    /// The verdict for a post that came back without an upload.
    private func noUpload(_ posted: Answer, _ state: State) {
        if posted.isFinal {
            result(.fail, "Strava did not take the file: \(outcome(posted, state))")
        } else {
            result(.undecided, pending(posted))
        }
    }

    /// Why an answer gives no verdict yet, and what settles it.
    private func pending(_ answer: Answer) -> String {
        if answer.isPost, answer.uploadID == nil {
            return "the post got an unclear answer (http \(answer.http)) and is not repeated: look at "
                + "strava.com for a test ride at that time"
        }
        if answer.http != 200 {
            return "the upload status could not be read (http \(answer.http)): run 'status' later"
        }
        return "Strava had not finished: run 'status' later"
    }

    /// An answer for a result line: its HTTP status and blanked wording.
    private func outcome(_ answer: Answer, _ state: State) -> String {
        "http=\(answer.http) status=\(scrub(answer.status)) error=\(errorText(answer, state))"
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
        return try await call(request, body: body, kind: "post " + kind)
    }

    private func read(_ uploadID: Int64, token: StravaRideUploadToken, kind: String) async throws -> Answer {
        try await call(
            StravaRideUploadAPI.statusRequest(accessToken: token.accessToken, uploadID: uploadID),
            body: nil, kind: "status " + kind
        )
    }

    private func get(_ path: String, token: StravaRideUploadToken, kind: String) async throws -> Answer {
        guard let url = URL(string: "https://\(StravaRideUploadAPI.host)/api/v3/\(path)") else {
            throw ProbeError.missing("a request could not be built")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        return try await call(request, body: nil, kind: "get " + kind, keepsAnswer: false)
    }

    /// Sends one request to Strava's own address, follows no redirect, and
    /// keeps the full answer on this phone only. An answer that lists or
    /// describes activities is not kept at all.
    private func call(
        _ request: URLRequest, body: Data?, kind: String, keepsAnswer: Bool = true
    ) async throws -> Answer {
        guard let url = request.url, StravaRideUploadTransport.isStrava(url) else {
            throw StravaRideUploadTransportError.notSent
        }
        let watch = StravaRideUploadTaskWatch()
        let data: Data
        let response: URLResponse
        do {
            if let body {
                (data, response) = try await session.upload(for: request, from: body, delegate: watch)
            } else {
                (data, response) = try await session.data(for: request, delegate: watch)
            }
        } catch {
            throw StravaRideUploadTransport.failure(for: error, bodyBytesSent: watch.bodyBytesSent)
        }
        guard let http = response as? HTTPURLResponse else { throw StravaRideUploadTransportError.noAnswer }
        keep(kind: kind, status: http.statusCode, body: keepsAnswer ? data : Data())
        let json = try? JSONSerialization.jsonObject(with: data)
        let fields = json as? [String: Any] ?? [:]
        let error = (fields["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var refusal: String?
        if let message = fields["message"] as? String {
            // A refusal: {"message": "...", "errors": [{"resource", "field", "code"}]}.
            let details = (fields["errors"] as? [[String: Any]] ?? []).map { item in
                ["resource", "field", "code"].compactMap { item[$0] as? String }.joined(separator: "/")
            }
            refusal = ([message] + details).joined(separator: " | ")
        }
        func windows(_ usage: String, _ limit: String) -> String {
            let both = [usage, limit].allSatisfy { name in
                let parts = (http.value(forHTTPHeaderField: name) ?? "").split(separator: ",")
                return parts.count == 2 && parts.allSatisfy { Int($0.trimmingCharacters(in: .whitespaces)) != nil }
            }
            return both ? "both" : "missing"
        }
        return Answer(
            http: http.statusCode,
            uploadID: (fields["id"] as? NSNumber)?.int64Value,
            externalID: fields["external_id"] as? String,
            error: error,
            refusal: refusal,
            status: fields["status"] as? String,
            activityID: (fields["activity_id"] as? NSNumber)?.int64Value,
            json: json,
            overallHeaders: windows("X-RateLimit-Usage", "X-RateLimit-Limit"),
            readHeaders: windows("X-ReadRateLimit-Usage", "X-ReadRateLimit-Limit"),
            isPost: body != nil
        )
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
            if next.http != 200 || next.isFinal { break }
        }
        guard let answer else { throw ProbeError.missing("no status was read") }
        return (answer, Int(Date().timeIntervalSince(started).rounded()), reads)
    }

    /// One read that tells whether this token may read activities at all.
    /// The cases of part 2 stop here until the server asks for that.
    private func canReadActivities(_ token: StravaRideUploadToken) async throws -> Bool {
        let answer = try await get("athlete/activities?per_page=1", token: token, kind: "may read")
        if answer.http == 200 { return true }
        result(.blocked, "this token may not read activities (http \(answer.http)): part 2 waits for the server step")
        return false
    }

    /// Searches the rider's activities round the ride's time for its UUID in
    /// `external_id`, as the server's list read will.
    private func searchList(
        for rideID: UUID, around start: Date, token: StravaRideUploadToken
    ) async throws -> (uploadID: Int64?, activityID: Int64?)? {
        let after = Int(start.timeIntervalSince1970) - 48 * 3_600
        let before = Int(start.timeIntervalSince1970) + 15 * 60 + 24 * 3_600
        let answer = try await get(
            "athlete/activities?after=\(after)&before=\(before)&per_page=200", token: token, kind: "list"
        )
        guard answer.http == 200, let rows = answer.json as? [[String: Any]] else {
            throw ProbeError.missing("the list could not be read (http \(answer.http))")
        }
        let wanted = rideID.uuidString.lowercased()
        for row in rows {
            guard let externalID = row["external_id"] as? String, externalID.lowercased().contains(wanted) else {
                continue
            }
            return ((row["upload_id"] as? NSNumber)?.int64Value, (row["id"] as? NSNumber)?.int64Value)
        }
        return nil
    }

    // MARK: - The made-up rides

    /// Ten past three at night, three days ago, in this phone's time zone.
    private static func nightStart() -> Date {
        let calendar = Calendar.current
        let day = Date().addingTimeInterval(-3 * 24 * 3_600)
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        parts.hour = 3
        parts.minute = 10
        return calendar.date(from: parts) ?? day
    }

    private func rideA(_ state: State) -> StravaRideUploadRide {
        ride(id: state.rideA, start: state.start, shift: 0, radius: 600)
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

    // MARK: - Result lines, without Strava's numbers

    private func say(_ text: String) {
        print("STRAVA-PROBE [\(tag)] \(text)")
    }

    private func result(_ result: Result, _ evidence: String) {
        say("RESULT=\(result.rawValue) \(evidence)")
    }

    private func sayDry(_ item: Case) {
        print("STRAVA-PROBE [\(item.id) \(item.name)] DRY part=\(item.part) sends: \(item.sends). pass: \(item.pass)")
    }

    private func yesNo(_ value: Int64?) -> String { value == nil ? "no" : "yes" }

    /// How Strava's `external_id` relates to the one that was sent.
    private func echo(sent: String, returned: String?) -> String {
        guard let returned, !returned.isEmpty else { return "missing" }
        if returned == sent { return "as-sent" }
        if returned.hasPrefix(sent) { return "as-sent+\(scrub(String(returned.dropFirst(sent.count))))" }
        if returned.lowercased().contains(sent.dropFirst("bicino-".count)) { return "contains-the-uuid" }
        return "different"
    }

    /// The only words of Strava's that are ever printed. Any other word, a
    /// name or a title among them, is blanked.
    private static let plainWords: Set<String> = [
        "a", "access", "accesstoken", "activities", "activity", "again", "already", "an", "and", "application",
        "are", "as", "at", "athlete", "authorization", "bad", "be", "been", "being", "by", "cannot", "code",
        "could", "created", "data", "deleted", "did", "does", "duplicate", "empty", "error", "errors",
        "exceeded", "exists", "field", "file", "fit", "for", "forbidden", "format", "formatted", "found", "from",
        "gpx", "gz", "has", "have", "href", "id", "improperly", "in", "information", "internal", "invalid", "is",
        "it", "large", "later", "limit", "malformed", "many", "missing", "no", "not", "of", "on", "or", "parse",
        "permission", "please", "point", "points", "processed", "processing", "rate", "read", "ready", "record",
        "request", "requests", "resource", "server", "size", "still", "supported", "tcx", "the", "there", "this",
        "time", "timeout", "to", "token", "too", "trackpoint", "trackpoints", "try", "type", "unable",
        "unauthorized", "unknown", "unrecognized", "unsupported", "upload", "uploads", "was", "were", "with",
        "write", "xml", "you", "your",
    ]

    /// Strava's wording, reduced to words from the list above. Every other
    /// word becomes "~" and every number "#".
    private func scrub(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "none" }
        var result = ""
        var word = ""
        var inNumber = false
        func closeWord() {
            guard !word.isEmpty else { return }
            result.append(Self.plainWords.contains(word.lowercased()) ? word : "~")
            word = ""
        }
        for character in text.prefix(200) {
            if character.isLetter {
                inNumber = false
                word.append(character)
            } else if character.isNumber {
                closeWord()
                if !inNumber { result.append("#") }
                inNumber = true
            } else {
                closeWord()
                inNumber = false
                result.append(" .,:;'\"/()<>=|-_".contains(character) ? character : "?")
            }
        }
        closeWord()
        return "\"\(result)\""
    }

    /// An answer's error for a result line: which test ride a duplicate
    /// names, or the blanked wording.
    private func errorText(_ answer: Answer, _ state: State) -> String {
        if answer.error == nil, let refusal = answer.refusal { return "refused \(scrub(refusal))" }
        return duplicateOrText(answer.error, state)
    }

    /// Undoes the HTML escapes Strava's error text may carry.
    private static func unescaped(_ text: String) -> String {
        var result = text
        for (escape, plain) in [
            ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"),
            ("&#x2F;", "/"), ("&#47;", "/"), ("&amp;", "&"),
        ] {
            result = result.replacingOccurrences(of: escape, with: plain, options: .caseInsensitive)
        }
        return result
    }

    private func textForm(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "none" }
        if Self.unescaped(text) != text { return "html-escaped" }
        return text.contains("<a ") ? "has-link" : "plain"
    }

    /// For a duplicate answer, which test ride's activity it names.
    private func duplicateTarget(_ text: String?, _ state: State) -> String {
        guard let text, let duplicate = StravaRideUploadAPI.duplicateActivity(in: Self.unescaped(text)) else {
            return "no duplicate answer"
        }
        guard let id = duplicate.id else { return "a duplicate, no activity named" }
        let needsUnescape = StravaRideUploadAPI.duplicateActivity(in: text)?.id != id
        if let ride = state.isTestActivity(id) {
            return "ride \(ride)'s activity" + (needsUnescape ? " (only after unescaping)" : "")
        }
        return "an activity this test does not know"
    }

    private func duplicateOrText(_ text: String?, _ state: State) -> String {
        let target = duplicateTarget(text, state)
        return target == "no duplicate answer" ? scrub(text) : "duplicate of \(target)"
    }

    private func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    private func describe(_ error: Error) -> String {
        switch error {
        case ProbeError.noState: return "nothing is remembered: run 'only-you' first"
        case ProbeError.noFile: return "the test file could not be built"
        case ProbeError.missing(let what): return what
        case StravaIntegrationClientError.notConnected: return "this phone is not connected to Strava"
        case StravaIntegrationClientError.activityScopeRequired, StravaIntegrationClientError.scopeRequired:
            return "upload is not allowed yet. In Bicino Dev open Settings, Strava, and turn on Upload Rides "
                + "to Strava: in this build the switch only opens Strava's sign-in and sends no ride"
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

    /// The state every sending case but the first needs: ride A sent and
    /// seen by the owner as Only You, and this case not started before.
    private func sendingState(for label: String) throws -> State {
        guard let state = loadState() else { throw ProbeError.noState }
        guard state.onlyYouConfirmed else {
            throw ProbeError.missing("ride A is not confirmed as Only You yet: nothing else may be sent")
        }
        guard !state.attempts.contains(label) else {
            throw ProbeError.missing("this case has sent its ride already: 'status' shows what became of it")
        }
        return state
    }

    private func loadState() -> State? { Self.storedState() }

    /// A state file that is there and cannot be read. It must not count as
    /// "nothing sent yet".
    private static var recordsAreUnreadable: Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: "state.json").path) && storedState() == nil
    }

    private static func storedState() -> State? {
        guard let data = try? Data(contentsOf: folder.appending(path: "state.json")) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    /// The folder holds Strava's numbers, so it stays on this phone: it is
    /// left out of iCloud and computer backups.
    private static func makeFolder() {
        var url = folder
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func save(_ state: State) {
        Self.makeFolder()
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: Self.folder.appending(path: "state.json"), options: .atomic)
        }
    }

    private func remember(_ answer: Answer, as label: String, ride: String, in state: inout State) {
        defer { save(state) }
        guard let uploadID = answer.uploadID else { return }
        state.uploads.append(.init(
            label: label, ride: ride, uploadID: uploadID, activityID: answer.activityID, sentAt: Date()
        ))
    }

    private func update(_ answer: Answer, uploadID: Int64, in state: inout State) {
        guard let index = state.uploads.firstIndex(where: { $0.uploadID == uploadID }) else { return }
        state.uploads[index].activityID = answer.activityID ?? state.uploads[index].activityID
        save(state)
    }

    /// Strava's numbers are kept seven days at most, here as everywhere.
    /// Checked at every launch of this build.
    private static func expireOldFiles() {
        let created = storedState()?.createdAt
            ?? (try? FileManager.default.attributesOfItem(atPath: folder.path)[.creationDate] as? Date)
        guard let created, Date().timeIntervalSince(created) > 7 * 24 * 3_600 else { return }
        try? FileManager.default.removeItem(at: folder)
        print("STRAVA-PROBE what this phone remembered of the test was older than seven days and is removed")
    }

    /// Strava's full answer, kept on this phone only.
    private func keep(kind: String, status: Int, body: Data) {
        Self.makeFolder()
        let text = String(data: body.prefix(64 * 1_024), encoding: .utf8) ?? ""
        let line = "\(Date().ISO8601Format()) [\(tag)] \(kind) http=\(status) \(text)\n"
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
