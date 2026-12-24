import Foundation

extension StravaIntegrationClient {
    /// Asks whether this phone may send this ride now. A grant carries the
    /// rider's own short-lived Strava token for this one send; it is used at
    /// once and never stored.
    func requestRideSend(_ body: StravaRideSendRequestBody) async throws -> StravaRideServerAnswer {
        let answer = try await rideAnswer(path: StravaRideServerAPI.sendRequestsPath, body: StravaRideServerAPI.encode(body))
        if answer.kind == .grant {
            guard answer.authorizationID == body.authorizationId, answer.requestID == body.requestId,
                  answer.grant?.token?.expiresAt != nil else { throw StravaRideServerError.unavailable }
        } else if answer.authorizationID != body.authorizationId && answer.kind != .needsRiderOK {
            throw StravaRideServerError.unavailable
        }
        return answer
    }

    /// Tells the server what one send did. Repeating it changes nothing.
    func reportRideSend(_ body: StravaRideReportBody) async throws -> StravaRideServerAnswer {
        let answer = try await rideAnswer(path: StravaRideServerAPI.reportsPath, body: StravaRideServerAPI.encode(body))
        guard ![.grant, .unknown, .unrecognized].contains(answer.kind) else { throw StravaRideServerError.unavailable }
        return answer
    }

    /// What the server knows of these rides under the phone's authorization.
    func rideStates(_ body: StravaRideStatesBody) async throws -> StravaRideStatesAnswer {
        do {
            let answer = try await postJSON(
                path: StravaRideServerAPI.statesPath,
                body: StravaRideServerAPI.encode(body),
                maximumBytes: 512 * 1_024
            )
            return try StravaRideServerAnswer.decodeStates(answer.data, receivedAt: answer.receivedAt)
        } catch {
            throw StravaRideServerError(error)
        }
    }

    private func rideAnswer(path: String, body: Data) async throws -> StravaRideServerAnswer {
        do {
            let answer = try await postJSON(path: path, body: body)
            return try StravaRideServerAnswer.decode(answer.data, receivedAt: answer.receivedAt)
        } catch {
            throw StravaRideServerError(error)
        }
    }
}

nonisolated extension StravaRideServerError {
    /// What a failed call means for upload. Only the server's own codes are
    /// authoritative; everything else is a call to try again later.
    init(_ error: Error) {
        switch error as? StravaIntegrationClientError {
        case .notConnected:
            self = .notConnected
        case .activityUploadUnavailable:
            self = .uploadPaused
        case .server(code: "strava_send_unknown", status: 404):
            self = .sendUnknown
        case .server(code: "strava_ride_request_invalid", status: 422):
            self = .requestRefused
        default:
            self = .unavailable
        }
    }
}
