import Foundation

/// Sends upload requests straight to Strava. The token in them belongs to the
/// rider and goes to Strava's own address only.
nonisolated enum StravaRideUploadTransport {
    static let maximumAnswerBytes = 64 * 1_024

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 180
        return URLSession(configuration: configuration)
    }

    static func send(
        using session: URLSession
    ) -> @Sendable (URLRequest, Data?) async throws -> StravaRideUploadResponse {
        { request, body in
            guard request.url?.scheme == "https", request.url?.host == StravaRideUploadAPI.host else {
                throw StravaRideUploadTransportError.notSent
            }
            let data: Data
            let response: URLResponse
            do {
                if let body {
                    (data, response) = try await session.upload(
                        for: request, from: body, delegate: StravaRideUploadNoRedirects()
                    )
                } else {
                    (data, response) = try await session.data(
                        for: request, delegate: StravaRideUploadNoRedirects()
                    )
                }
            } catch {
                throw failure(for: error)
            }
            guard let http = response as? HTTPURLResponse else {
                throw StravaRideUploadTransportError.noAnswer
            }
            return StravaRideUploadResponse(
                status: http.statusCode,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                body: data.count <= maximumAnswerBytes ? data : Data()
            )
        }
    }

    /// Only failures that end before any request is written count as "not
    /// sent". Everything else, a timeout or a lost connection included, may
    /// have reached Strava.
    static func failure(for error: Error) -> StravaRideUploadTransportError {
        guard let code = (error as? URLError)?.code else { return .noAnswer }
        switch code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .internationalRoamingOff, .dataNotAllowed, .callIsActive, .secureConnectionFailed,
             .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection:
            return .notSent
        default:
            return .noAnswer
        }
    }
}

/// A redirect would carry the rider's token to another address, so none is
/// followed. Written with a completion handler: the `async` form of this
/// delegate method crashes the Swift compiler in the app's build settings.
private nonisolated final class StravaRideUploadNoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
