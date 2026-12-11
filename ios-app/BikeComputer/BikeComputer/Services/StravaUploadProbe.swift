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
/// the owner has seen on strava.com that the ride is Only You.
///
/// The console gets result lines without Strava's numbers, without the token
/// and without anything about the account. Strava's full answers stay in a
/// file inside the app's own folder on this phone, for seven days at most.
@MainActor
final class StravaUploadProbe {
    static let argumentPrefix = "--strava-upload-probe="
    static let approvalPrefix = "--strava-upload-probe-approved="
    private static var running: StravaUploadProbe?

    static func startIfRequested(client: StravaIntegrationClient, reader: StravaRideHealthReader) {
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
             pass: "exactly one activity"),
        Case(id: "T4", name: "heart-rate-only", part: 1, sends: "ride E: heart rate, no positions",
             pass: "activity created; then the owner sees a ride without a map, with heart rate"),
        Case(id: "T5", name: "same-time", part: 1, sends: "ride D: another track at ride A's time",
             pass: "no right answer: accepted, or refused as a duplicate and of which test ride"),
        Case(id: "T6", name: "after-delete", part: 1,
             sends: "one status read, then ride A again; run after ride A's activity was deleted",
             pass: "ride A's upload status says the created activity was deleted"),
        Case(id: "T7", name: "status", part: 1, sends: "nothing; one status read per remembered upload",
             pass: "every upload status still answers (run after 1 h, 1 d, 3 d and on day 7)"),
        Case(id: "T8", name: "second-phone", part: 1,
             sends: "nothing; holds one token for 8 minutes, 17 status reads",
             pass: "no right answer: whether the held token and the server's next token still work"),
        Case(id: "T8", name: "second-phone-later", part: 1, sends: "nothing; one status read",
             pass: "no right answer: whether the token the server refreshed still works"),
        Case(id: "T9", name: "health-ids", part: 1,
             sends: "nothing to Strava; reads the newest Bicino rides from Health",
             pass: "the same ride shows the same UUID fingerprint on both phones"),
        Case(id: "T11", name: "lost-receipt", part: 2, sends: "ride F, once",
             pass: "a list read finds the ride by external_id and its row carries the hidden upload ID"),
        Case(id: "T12", name: "lost-receipt-deleted", part: 2,
             sends: "ride G, once; run again after its activity was deleted",
             pass: "the search finds nothing, the upload status says deleted, nothing is sent again"),
        Case(id: "T13", name: "verify", part: 2, sends: "nothing; reads test activities A and E",
             pass: "ride A is only_me; ride E has heart rate and no map; device name Bicino One"),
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
        var waitsForDeletionOfG = false
        var uploads: [Upload] = []

        func activity(of ride: String) -> Int64? {
            uploads.first(where: { $0.ride == ride && $0.activityID != nil })?.activityID
        }
    }

    /// One answer from Strava, reduced to what the cases look at.
    private struct Answer {
        var http: Int
        var uploadID: Int64?
        var externalID: String?
        var error: String?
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
        expireOldFiles()
        if name == "plan" {
            for item in Self.cases { sayDry(item) }
            say("not run live: a real 429 (it would use up the app's shared limit)")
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
        say("start, live")
        do {
            switch name {
            case "only-you": try await onlyYou()
            case "only-you-confirmed": try onlyYouConfirmed()
            case "same-again": try await sameAgain()
            case "twice-at-once": try await twiceAtOnce()
            case "heart-rate-only": try await heartRateOnly()
            case "same-time": try await sameTime()
            case "after-delete": try await afterDelete()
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
        if loadState() != nil {
            result(.blocked, "already run. 'forget' starts over; earlier test rides stay on Strava until deleted")
            return
        }
        var state = State(start: Self.nightStart())
        let token = try await client.rideUploadToken()
        let sent = StravaRideUploadAPI.externalID(for: state.rideA)
        let posted = try await post(try file(for: rideA(state)), rideID: state.rideA, token: token, kind: "A")
        remember(posted, as: "first", ride: "A", in: &state)
        say("answer to the post: http=\(posted.http) upload_id=\(yesNo(posted.uploadID)) "
            + "external_id=\(echo(sent: sent, returned: posted.externalID)) status=\(scrub(posted.status)) "
            + "error=\(duplicateOrText(posted.error, state)) "
            + "usage_headers=overall:\(posted.overallHeaders),read:\(posted.readHeaders)")
        guard let uploadID = posted.uploadID else {
            result(.fail, "Strava gave no upload to ask about")
            return
        }
        let done = try await poll(uploadID, token: token, kind: "A")
        update(done.answer, uploadID: uploadID, in: &state)
        say("upload status: activity=\(yesNo(done.answer.activityID)) after \(done.seconds)s and "
            + "\(done.reads) reads, external_id=\(echo(sent: sent, returned: done.answer.externalID)) "
            + "status=\(scrub(done.answer.status)) error=\(duplicateOrText(done.answer.error, state)) "
            + "usage_headers=overall:\(done.answer.overallHeaders),read:\(done.answer.readHeaders)")
        var missing: [String] = []
        if done.answer.activityID == nil { missing.append("no activity was created") }
        let echoes = [posted.externalID, done.answer.externalID].map { echo(sent: sent, returned: $0) }
        if !echoes.contains(where: { $0.hasPrefix("as-sent") }) { missing.append("external_id did not come back") }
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
        guard state.activity(of: "A") != nil else { throw ProbeError.missing("ride A has no activity yet") }
        state.onlyYouConfirmed = true
        save(state)
        result(.pass, "recorded: the owner saw ride A as Only You. The other cases may send now")
    }

    /// T2. The same file once more, after the first is done.
    private func sameAgain() async throws {
        var state = try sendingState()
        guard let first = state.activity(of: "A") else { throw ProbeError.missing("ride A has no activity yet") }
        let token = try await client.rideUploadToken()
        let posted = try await post(try file(for: rideA(state)), rideID: state.rideA, token: token, kind: "A again")
        remember(posted, as: "same-again", ride: "A", in: &state)
        var final = posted
        var place = "post"
        if let uploadID = posted.uploadID, posted.error == nil, posted.activityID == nil {
            final = try await poll(uploadID, token: token, kind: "A again").answer
            update(final, uploadID: uploadID, in: &state)
            place = "status"
        }
        say("answer came in the \(place): http=\(final.http) status=\(scrub(final.status)) "
            + "error=\(duplicateOrText(final.error, state)) text_form=\(textForm(final.error))")
        if let activity = final.activityID, activity != first {
            result(.fail, "a second activity was created from the same file; it needs deleting")
        } else if final.activityID == first {
            result(.pass, "no new activity: Strava answered with ride A's own activity")
        } else if duplicateTarget(final.error, state).hasPrefix("ride A") {
            result(.pass, "no new activity: duplicate of ride A's activity, in the \(place)")
        } else if StravaRideUploadAPI.duplicateActivity(in: Self.unescaped(final.error ?? "")) != nil {
            result(.fail, "duplicate answer, but it does not name ride A's activity")
        } else {
            result(.fail, "no new activity seen, and no duplicate answer either: the outcome is unclear")
        }
    }

    /// T3. One file twice at the same moment.
    private func twiceAtOnce() async throws {
        var state = try sendingState()
        let token = try await client.rideUploadToken()
        let payload = try self.file(
            for: self.ride(id: state.rideC, start: state.start + 3_600, shift: 0.01, radius: 500)
        )
        let rideC = state.rideC
        async let left = post(payload, rideID: rideC, token: token, kind: "C left")
        async let right = post(payload, rideID: rideC, token: token, kind: "C right")
        let answers = try await [left, right]
        var activities = Set<Int64>()
        for (index, posted) in answers.enumerated() {
            let label = index == 0 ? "twice-left" : "twice-right"
            remember(posted, as: label, ride: "C", in: &state)
            var final = posted
            if let uploadID = posted.uploadID, posted.error == nil, posted.activityID == nil {
                final = try await poll(uploadID, token: token, kind: label).answer
                update(final, uploadID: uploadID, in: &state)
            }
            if let activity = final.activityID { activities.insert(activity) }
            say("\(label): post http=\(posted.http) upload_id=\(yesNo(posted.uploadID)) "
                + "activity=\(yesNo(final.activityID)) status=\(scrub(final.status)) "
                + "error=\(duplicateOrText(final.error, state))")
        }
        switch activities.count {
        case 1: result(.pass, "exactly one activity")
        case 0: result(.fail, "no activity at all")
        default: result(.fail, "\(activities.count) activities from one file; the extra one needs deleting")
        }
    }

    /// T4. A ride with heart rate and no positions.
    private func heartRateOnly() async throws {
        var state = try sendingState()
        let token = try await client.rideUploadToken()
        var noRoute = self.ride(id: state.rideE, start: state.start + 2 * 3_600, shift: 0, radius: 600)
        noRoute.locations = []
        let posted = try await post(try self.file(for: noRoute), rideID: state.rideE, token: token, kind: "E")
        remember(posted, as: "heart-rate-only", ride: "E", in: &state)
        var final = posted
        if let uploadID = posted.uploadID, posted.error == nil, posted.activityID == nil {
            final = try await poll(uploadID, token: token, kind: "E").answer
            update(final, uploadID: uploadID, in: &state)
        }
        say("post http=\(posted.http) activity=\(yesNo(final.activityID)) status=\(scrub(final.status)) "
            + "error=\(duplicateOrText(final.error, state))")
        if final.activityID != nil {
            result(.needsOwner, "Strava created an activity. On strava.com, does the newest 'Bicino test ride "
                + "(delete me)' show no map, and heart rate?")
        } else {
            result(.fail, "Strava did not make an activity from a file without positions")
        }
    }

    /// T5. Another ride at ride A's time, as if from another app.
    private func sameTime() async throws {
        var state = try sendingState()
        let token = try await client.rideUploadToken()
        let payload = try self.file(
            for: self.ride(id: state.rideD, start: state.start, shift: 0.02, radius: 400)
        )
        let posted = try await post(payload, rideID: state.rideD, token: token, kind: "D")
        remember(posted, as: "same-time", ride: "D", in: &state)
        var final = posted
        if let uploadID = posted.uploadID, posted.error == nil, posted.activityID == nil {
            final = try await poll(uploadID, token: token, kind: "D").answer
            update(final, uploadID: uploadID, in: &state)
        }
        if final.activityID != nil {
            result(.info, "accepted: Strava made a second activity at the same time; it needs deleting")
        } else {
            result(.info, "not accepted: status=\(scrub(final.status)) error=\(duplicateOrText(final.error, state))")
        }
    }

    /// T6. After ride A's activity was deleted on strava.com.
    private func afterDelete() async throws {
        var state = try sendingState()
        guard let first = state.uploads.first(where: { $0.label == "first" }) else {
            throw ProbeError.missing("ride A was never sent")
        }
        let token = try await client.rideUploadToken()
        let now = try await read(first.uploadID, token: token, kind: "A after delete")
        say("upload status of ride A: http=\(now.http) status=\(scrub(now.status)) "
            + "error=\(duplicateOrText(now.error, state)) "
            + "activity_in_answer=\(yesNo(now.activityID))")
        if now.saysDeleted {
            result(.pass, "the upload status says the created activity was deleted")
        } else {
            result(.fail, "the upload status does not say deleted. Was ride A's activity deleted on strava.com?")
            return
        }
        let posted = try await post(try file(for: rideA(state)), rideID: state.rideA, token: token, kind: "A after delete")
        remember(posted, as: "after-delete", ride: "A", in: &state)
        var final = posted
        if let uploadID = posted.uploadID, posted.error == nil, posted.activityID == nil {
            final = try await poll(uploadID, token: token, kind: "A after delete").answer
            update(final, uploadID: uploadID, in: &state)
        }
        if final.activityID != nil {
            result(.info, "the same file became a new activity after the deletion; it needs deleting")
        } else {
            result(.info, "the same file was not accepted after the deletion: status=\(scrub(final.status)) "
                + "error=\(duplicateOrText(final.error, state))")
        }
    }

    /// T7. What each upload status says now.
    private func status() async throws {
        guard let state = loadState() else { throw ProbeError.noState }
        guard !state.uploads.isEmpty else { throw ProbeError.missing("nothing was sent yet") }
        let token = try await client.rideUploadToken()
        let hours = Int(Date().timeIntervalSince(state.createdAt) / 3_600)
        var answering = 0
        for upload in state.uploads {
            let answer = try await read(upload.uploadID, token: token, kind: "status")
            if answer.http == 200 { answering += 1 }
            say("'\(upload.label)' \(hours) h after the first send: http=\(answer.http) "
                + "status=\(scrub(answer.status)) error=\(duplicateOrText(answer.error, state)) "
                + "activity_in_answer=\(yesNo(answer.activityID)) says_deleted=\(answer.saysDeleted ? "yes" : "no")")
        }
        if answering == state.uploads.count {
            result(.pass, "all \(answering) upload statuses still answer after \(hours) h")
        } else {
            result(.fail, "\(state.uploads.count - answering) of \(state.uploads.count) no longer answer after \(hours) h")
        }
    }

    /// T8. Keeps one token for eight minutes and asks Strava with it every
    /// half minute, while a second phone signs in for routes only.
    private func secondPhone() async throws {
        guard var state = loadState() else { throw ProbeError.noState }
        guard let uploadID = state.uploads.first?.uploadID else { throw ProbeError.missing("nothing was sent yet") }
        let token = try await client.rideUploadToken()
        state.heldTokenExpiry = token.expiresAt
        save(state)
        say("holding one token for eight minutes: sign in on the second phone now, for routes only")
        var last: Int?
        for round in 0..<16 {
            let answer = try await read(uploadID, token: token, kind: "held token")
            if answer.http != last {
                say("held token after \(round * 30)s: http=\(answer.http) error=\(scrub(answer.error))")
                last = answer.http
            }
            try await Task.sleep(for: .seconds(30))
        }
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
        do {
            let fresh = try await client.rideUploadToken()
            let answer = try await read(uploadID, token: fresh, kind: "refreshed token")
            result(.info, "the refreshed token: \(answer.http == 200 ? "works" : "refused (http \(answer.http))"), "
                + "refreshed=\(fresh.expiresAt > held.addingTimeInterval(60) ? "yes" : "no")")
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
            let time = "\(Int(ride.startDate.timeIntervalSince1970.rounded()))-\(Int(ride.endDate.timeIntervalSince1970.rounded()))"
            say("ride \(index + 1): time=\(fingerprint(time)) uuid=\(fingerprint(ride.workoutID.uuidString.lowercased()))")
        }
        result(.info, "compare with the other phone: the same time fingerprint should carry the same uuid fingerprint")
    }

    /// T11. A send whose answer is treated as lost: can a list read find it?
    private func lostReceipt() async throws {
        var state = try sendingState()
        let token = try await client.rideUploadToken()
        guard try await canReadActivities(token) else { return }
        let start = state.start + 3 * 3_600
        let posted = try await post(
            try file(for: ride(id: state.rideF, start: start, shift: 0.03, radius: 450)),
            rideID: state.rideF, token: token, kind: "F"
        )
        remember(posted, as: "lost-receipt", ride: "F", in: &state)
        guard let hidden = posted.uploadID else {
            result(.fail, "Strava gave no upload: post http=\(posted.http) "
                + "error=\(duplicateOrText(posted.error, state))")
            return
        }
        // From here the search behaves as if the answer above never arrived.
        var readyRound: Int?
        var listedRound: Int?
        var rowHasUploadID = false
        var rowMatchesHidden = false
        var waited = 0
        for (round, wait) in [2, 3, 5, 10, 20, 40, 60].enumerated() {
            try await Task.sleep(for: .seconds(wait))
            waited += wait
            if readyRound == nil {
                let now = try await read(hidden, token: token, kind: "F status")
                update(now, uploadID: hidden, in: &state)
                if now.activityID != nil { readyRound = round }
            }
            let row = try await searchList(for: state.rideF, around: start, token: token)
            if let row {
                listedRound = round
                rowHasUploadID = row.uploadID != nil
                rowMatchesHidden = row.uploadID == hidden
                break
            }
        }
        say("ready_in_status_round=\(readyRound.map(String.init) ?? "never") "
            + "listed_round=\(listedRound.map(String.init) ?? "never") waited=\(waited)s "
            + "row_has_upload_id=\(rowHasUploadID ? "yes" : "no")")
        if listedRound != nil, rowMatchesHidden {
            result(.pass, "the list read found the ride by its external_id, with the hidden upload ID")
        } else if listedRound != nil {
            result(.fail, "found by external_id, but the row does not carry the upload ID")
        } else {
            result(.fail, "not found in the list within \(waited)s (an Only You ride is listed only "
                + "with the permission to read private activities)")
        }
    }

    /// T12. A ride deleted before it is searched for. First run sends it;
    /// the run after the owner deleted it searches.
    private func lostReceiptDeleted() async throws {
        var state = try sendingState()
        let token = try await client.rideUploadToken()
        guard try await canReadActivities(token) else { return }
        let start = state.start + 4 * 3_600
        if !state.waitsForDeletionOfG {
            let posted = try await post(
                try file(for: ride(id: state.rideG, start: start, shift: 0.04, radius: 550)),
                rideID: state.rideG, token: token, kind: "G"
            )
            remember(posted, as: "lost-receipt-deleted", ride: "G", in: &state)
            guard let uploadID = posted.uploadID else {
                result(.fail, "Strava gave no upload: post http=\(posted.http) "
                + "error=\(duplicateOrText(posted.error, state))")
                return
            }
            let done = try await poll(uploadID, token: token, kind: "G")
            update(done.answer, uploadID: uploadID, in: &state)
            guard done.answer.activityID != nil else {
                result(.fail, "Strava made no activity to delete: status=\(scrub(done.answer.status))")
                return
            }
            state.waitsForDeletionOfG = true
            save(state)
            result(.needsOwner, "delete the newest 'Bicino test ride (delete me)' on strava.com, then run this case again")
            return
        }
        guard let upload = state.uploads.first(where: { $0.label == "lost-receipt-deleted" }) else {
            throw ProbeError.missing("ride G was never sent")
        }
        let row = try await searchList(for: state.rideG, around: start, token: token)
        let now = try await read(upload.uploadID, token: token, kind: "G status")
        say("found_in_list=\(row == nil ? "no" : "yes") upload_status_says_deleted=\(now.saysDeleted ? "yes" : "no") "
            + "status=\(scrub(now.status)) error=\(duplicateOrText(now.error, state))")
        state.waitsForDeletionOfG = false
        save(state)
        if row == nil, now.saysDeleted {
            result(.pass, "the search finds nothing and the upload status says deleted; the probe sent nothing again")
        } else if row != nil {
            result(.fail, "the ride is still in the list. Was it deleted on strava.com?")
        } else {
            result(.fail, "the search finds nothing, and the upload status does not say deleted")
        }
    }

    /// T13. Reads test activities A and E back.
    private func verify() async throws {
        guard let state = loadState() else { throw ProbeError.noState }
        let token = try await client.rideUploadToken()
        guard try await canReadActivities(token) else { return }
        var failures: [String] = []
        for (ride, wantsMap) in [("A", true), ("E", false)] {
            guard let activity = state.activity(of: ride) else {
                failures.append("ride \(ride) has no activity")
                continue
            }
            let answer = try await get("activities/\(activity)", token: token, kind: "activity \(ride)")
            guard answer.http == 200, let fields = answer.json as? [String: Any] else {
                failures.append("ride \(ride) could not be read (http \(answer.http))")
                continue
            }
            let visibility = fields["visibility"] as? String ?? "missing"
            let heartRate = fields["has_heartrate"] as? Bool ?? false
            let polyline = ((fields["map"] as? [String: Any])?["summary_polyline"] as? String) ?? ""
            let device = fields["device_name"] as? String ?? ""
            say("ride \(ride): visibility=\(visibility) has_heartrate=\(heartRate ? "yes" : "no") "
                + "map=\(polyline.isEmpty ? "none" : "yes") device_is_bicino_one=\(device == "Bicino One" ? "yes" : "no")")
            if visibility != "only_me" { failures.append("ride \(ride) is not only_me") }
            if device != "Bicino One" { failures.append("ride \(ride) does not show Bicino One") }
            if polyline.isEmpty == wantsMap { failures.append("ride \(ride): map \(wantsMap ? "missing" : "present")") }
            if !heartRate { failures.append("ride \(ride) has no heart rate") }
        }
        if failures.isEmpty {
            result(.pass, "rides A and E read back as expected")
        } else {
            result(.fail, failures.joined(separator: "; "))
        }
    }

    private func forget() {
        try? FileManager.default.removeItem(at: Self.folder)
        result(.pass, "forgot the remembered uploads and Strava's answers on this phone")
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
        return try await call(request, body: nil, kind: "get " + kind)
    }

    /// Sends one request to Strava's own address, follows no redirect, and
    /// keeps the full answer on this phone only.
    private func call(_ request: URLRequest, body: Data?, kind: String) async throws -> Answer {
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
        keep(kind: kind, status: http.statusCode, body: data)
        let json = try? JSONSerialization.jsonObject(with: data)
        let fields = json as? [String: Any] ?? [:]
        var text = (fields["error"] as? String) ?? ""
        if text.isEmpty, let message = fields["message"] as? String {
            // A refusal: {"message": "...", "errors": [{"resource", "field", "code"}]}.
            let details = (fields["errors"] as? [[String: Any]] ?? []).map { item in
                ["resource", "field", "code"].compactMap { item[$0] as? String }.joined(separator: "/")
            }
            text = ([message] + details).joined(separator: " | ")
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
            error: text.isEmpty ? nil : text,
            status: fields["status"] as? String,
            activityID: (fields["activity_id"] as? NSNumber)?.int64Value,
            json: json,
            overallHeaders: windows("X-RateLimit-Usage", "X-RateLimit-Limit"),
            readHeaders: windows("X-ReadRateLimit-Usage", "X-ReadRateLimit-Limit")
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
            if next.http != 200 || next.activityID != nil || next.error != nil { break }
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
        if let upload = state.uploads.first(where: { $0.activityID == id }) {
            return "ride \(upload.ride)'s activity" + (needsUnescape ? " (only after unescaping)" : "")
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
        case ProbeError.noState: return "nothing remembered yet: run 'only-you' first"
        case ProbeError.noFile: return "the test file could not be built"
        case ProbeError.missing(let what): return what
        case StravaIntegrationClientError.notConnected: return "this phone is not connected to Strava"
        case StravaIntegrationClientError.activityScopeRequired, StravaIntegrationClientError.scopeRequired:
            return "upload is not allowed yet: turn on Upload Rides to Strava and sign in"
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

    /// The state every sending case but the first needs: ride A sent, and
    /// seen by the owner as Only You.
    private func sendingState() throws -> State {
        guard let state = loadState() else { throw ProbeError.noState }
        guard state.onlyYouConfirmed else {
            throw ProbeError.missing("ride A is not confirmed as Only You yet: nothing else may be sent")
        }
        return state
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

    private func remember(_ answer: Answer, as label: String, ride: String, in state: inout State) {
        // Saved even without an upload, so a second 'only-you' cannot start.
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
    private func expireOldFiles() {
        let folder = Self.folder
        let created = loadState()?.createdAt
            ?? (try? FileManager.default.attributesOfItem(atPath: folder.path)[.creationDate] as? Date)
        guard let created, Date().timeIntervalSince(created) > 7 * 24 * 3_600 else { return }
        try? FileManager.default.removeItem(at: folder)
        say("what this phone remembered of the test was older than seven days and is removed")
    }

    /// Strava's full answer, kept on this phone only.
    private func keep(kind: String, status: Int, body: Data) {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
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
