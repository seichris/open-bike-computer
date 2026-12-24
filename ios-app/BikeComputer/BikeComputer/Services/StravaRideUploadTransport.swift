import Foundation

/// Sends upload requests straight to Strava. The token in them belongs to the
/// rider and goes to Strava's own address only.
nonisolated enum StravaRideUploadTransport {
    static let maximumAnswerBytes = StravaRideUploadAPI.maximumAnswerBytes + 1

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

    /// Posts one file to Strava's uploads endpoint.
    static func post(
        using session: URLSession
    ) -> @Sendable (URLRequest, Data) async throws -> StravaRideUploadResponse {
        { request, body in
            guard let url = request.url, isStrava(url) else {
                throw StravaRideUploadTransportError.notSent
            }
            let watch = StravaRideUploadTaskWatch()
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.upload(for: request, from: body, delegate: watch)
            } catch {
                throw failure(for: error, bodyBytesSent: watch.bodyBytesSent)
            }
            guard let http = response as? HTTPURLResponse else {
                throw StravaRideUploadTransportError.noAnswer
            }
            return StravaRideUploadResponse(
                status: http.statusCode,
                // A longer answer is no answer to the outcome table.
                body: data.count <= maximumAnswerBytes ? data : Data(),
                rateLimitUsage: http.value(forHTTPHeaderField: "X-RateLimit-Usage"),
                rateLimitLimit: http.value(forHTTPHeaderField: "X-RateLimit-Limit")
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
