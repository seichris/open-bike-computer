import Foundation

/// The rider's own short-lived Strava token, for one upload from the phone.
/// Bicino's server issues a fresh one for every upload; the app never stores it.
nonisolated struct StravaRideUploadToken: Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible {
    let accessToken: String
    let expiresAt: Date

    /// Checks a token answer before it is used. The token goes into a request
    /// header, so anything but a plain token is refused.
    static func validated(
        tokenType: String, accessToken: String, expiresAt: Date, now: Date
    ) -> StravaRideUploadToken? {
        let remaining = expiresAt.timeIntervalSince(now)
        guard tokenType == "Bearer",
              accessToken.range(of: "^[A-Za-z0-9._~+/=-]{16,512}$", options: .regularExpression) != nil,
              remaining > 60, remaining <= 7 * 60 * 60 else { return nil }
        return StravaRideUploadToken(accessToken: accessToken, expiresAt: expiresAt)
    }

    /// Never prints the token itself.
    var description: String { "StravaRideUploadToken(expiresAt: \(expiresAt))" }
    var debugDescription: String { description }
}

/// Strava's upload endpoint: the request Bicino sends and what its answers mean.
/// See https://developers.strava.com/docs/uploads/.
nonisolated enum StravaRideUploadAPI {
    static let host = "www.strava.com"
    static let uploadsURL = URL(string: "https://www.strava.com/api/v3/uploads")!
    /// A gzip file above this is not sent. Strava accepts up to 25 MB.
    static let maximumFileBytes = 20 * 1_024 * 1_024

    /// What one answer from Strava means for the ride.
    enum Outcome: Equatable, Sendable {
        /// Strava has the file and is still working on it.
        case processing(uploadID: Int64)
        case finished(activityID: Int64?)
        /// A duplicate may belong to a different recording. Only the
        /// server can settle it against the canonical file.
        case duplicate(activityID: Int64?)
        case deleted
        case unclear
        /// Strava will not take this file.
        case refused(String)
        /// The token was not accepted: the rider must allow uploads again.
        case unauthorized
        case rateLimited(retryAfterSeconds: TimeInterval?)
        /// Strava had a problem of its own; the same request may work later.
        case unavailable
    }

    /// Names the upload at Strava after Health's workout, so one workout is
    /// one upload however often it is tried.
    static func externalID(for workoutID: UUID) -> String {
        "bicino-" + workoutID.uuidString.lowercased()
    }

    static func uploadRequest(
        accessToken: String,
        workoutID: UUID,
        format: StravaRideFileFormat,
        boundary: String = "bicino-" + UUID().uuidString
    ) -> URLRequest {
        var request = URLRequest(url: uploadsURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        return request
    }

    /// The multipart body. No name or description is sent, so Strava titles
    /// the activity as it does for any device, and `trainer` and `commute`
    /// are left out because a zero there overrides Strava's own detection.
    static func uploadBody(
        compressedFile: Data,
        workoutID: UUID,
        format: StravaRideFileFormat,
        boundary: String,
        canonicalID: String? = nil
    ) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        field("data_type", format.compressedDataType)
        let identifier = canonicalID ?? externalID(for: workoutID)
        field("external_id", identifier)
        field("sport_type", "Ride")
        let fileName = "\(identifier).\(format.compressedDataType)"
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8
        ))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(compressedFile)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    static func statusRequest(accessToken: String, uploadID: Int64) -> URLRequest {
        var request = URLRequest(url: uploadsURL.appendingPathComponent(String(uploadID)))
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        return request
    }

    /// Reads an answer to either request.
    static func outcome(
        status: Int, retryAfter: String?, body: Data
    ) -> Outcome {
        let document = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let error = document?["error"] as? String ?? ""
        let wording = document?["status"] as? String ?? ""
        let details = (document?["errors"] as? [[String: Any]] ?? []).prefix(16)
            .flatMap { [$0["code"] as? String, $0["field"] as? String] }.compactMap { $0 }
        for text in [error, wording] + details {
            if text.lowercased().contains("the created activity has been deleted.") { return .deleted }
            if let duplicate = duplicateActivity(in: text) { return .duplicate(activityID: duplicate.id) }
        }
        if !error.isEmpty || (!(200..<300).contains(status) && !wording.isEmpty) { return .unclear }
        switch status {
        case 200..<300:
            guard let document else { return .unavailable }
            if let activityID = integer(document["activity_id"]) {
                return .finished(activityID: activityID)
            }
            guard let uploadID = uploadIdentifier(document) else { return .unavailable }
            return .processing(uploadID: uploadID)
        case 401:
            return .unauthorized
        case 403:
            // Strava answers 403 when the token lacks activity:write.
            return .unauthorized
        case 429:
            return .rateLimited(retryAfterSeconds: seconds(inRetryAfter: retryAfter))
        case 404: return .unclear
        case 400, 409, 413, 415, 422:
            let text = (document?["error"] as? String) ?? (document?["message"] as? String) ?? ""
            if let duplicate = duplicateActivity(in: text) { return .duplicate(activityID: duplicate.id) }
            return .refused(text.isEmpty ? "Strava did not accept the ride (\(status))." : plainText(text))
        default:
            return .unavailable
        }
    }

    /// A `Retry-After` given as whole seconds. Anything else, a date or a
    /// number in another notation included, counts as not given.
    static func seconds(inRetryAfter header: String?) -> TimeInterval? {
        guard let header, (1...6).contains(header.count),
              header.allSatisfy({ $0.isASCII && $0.isNumber }),
              let seconds = Int(header) else { return nil }
        return TimeInterval(seconds)
    }

    /// Strava reports a ride it already has as an error such as
    /// "ride.tcx.gz duplicate of activity 21234316", sometimes with a link
    /// to `/activities/21234316` instead. The named activity still needs verification.
    static func duplicateActivity(in error: String) -> (id: Int64?, found: Bool)? {
        guard let marker = error.range(of: "duplicate of", options: .caseInsensitive) else { return nil }
        let tail = error[marker.upperBound...]
        for prefix in ["/activities/", "activity "] {
            guard let start = tail.range(of: prefix, options: .caseInsensitive) else { continue }
            let digits = tail[start.upperBound...].prefix { $0.isASCII && $0.isNumber }
            if let id = Int64(digits), id > 0 { return (id, true) }
        }
        return (nil, true)
    }

    static func uploadIdentifier(_ document: [String: Any]) -> Int64? {
        if let raw = document["id_str"] as? String, let id = Int64(raw), id > 0, String(id) == raw {
            return id
        }
        return integer(document["id"])
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        guard let id = Int64(number.stringValue), id > 0 else { return nil }
        return id
    }

    /// Strava's messages may carry markup; the app shows text only.
    private static func plainText(_ text: String) -> String {
        var result = ""
        var insideTag = false
        for character in text {
            if character == "<" { insideTag = true } else if character == ">" { insideTag = false }
            else if !insideTag { result.append(character) }
        }
        return String(result.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }
}
