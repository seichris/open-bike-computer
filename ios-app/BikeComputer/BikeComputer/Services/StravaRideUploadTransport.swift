import Foundation

/// Sends upload requests straight to Strava. The token in them belongs to the
/// rider and goes to Strava's own address only.
nonisolated enum StravaRideUploadTransport {
    static let maximumAnswerBytes = 64 * 1_024
    /// This branch is the Strava test's probe build and is never merged. The
    /// app's own upload code in it must not reach Strava: only the probe's
    /// made-up rides go out, each behind its own approval.
    static let probeBuildSendsNoRides = true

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
            guard !probeBuildSendsNoRides else { throw StravaRideUploadTransportError.notSent }
            guard let url = request.url, isStrava(url) else {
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
                throw failure(for: error, bodyBytesSent: watch.bodyBytesSent)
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

    /// Strava's own address and nothing that merely looks like it.
    static func isStrava(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == StravaRideUploadAPI.host
            && url.port == nil && url.user == nil && url.password == nil
    }

    /// Only a failure that ends before any of the file is written counts as
    /// "not sent". Everything else, a timeout or a lost connection included,
    /// may have reached Strava. The kind of failure alone is not proof: once
    /// part of the file has left, even "no internet" means the fate of the
    /// request is unknown.
    static func failure(for error: Error, bodyBytesSent: Int64 = 0) -> StravaRideUploadTransportError {
        guard bodyBytesSent == 0, let code = (error as? URLError)?.code else { return .noAnswer }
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

/// Watches one request. A redirect would carry the rider's token to another
/// address, so none is followed; and it counts how much of the file left the
/// phone, which decides whether a failed upload may be tried again unasked.
/// Written with completion handlers: the `async` form of the redirect method
/// crashes the Swift compiler in the app's build settings.
nonisolated final class StravaRideUploadTaskWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: Int64 = 0

    var bodyBytesSent: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64
    ) {
        lock.lock()
        sent = max(sent, totalBytesSent)
        lock.unlock()
    }
}
