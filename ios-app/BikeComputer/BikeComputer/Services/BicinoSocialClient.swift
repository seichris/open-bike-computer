import Foundation

enum SocialFailure: LocalizedError, Equatable {
    case unavailable, signedOut, cancelled, accountChanged, invalidResponse
    /// The identity provider no longer knows this account. This is not proof that
    /// a Bicino deletion completed; only the server or a deletion receipt can say so.
    case identityMissing
    case server(String)

    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? SocialFailure) == .cancelled
            || (error as? URLError)?.code == .cancelled
    }

    /// These are definitive account failures after the HTTP client's bounded
    /// refresh retry. Provider/network outages deliberately do not end a session.
    var endsAccountSession: Bool {
        switch self {
        case .signedOut, .accountChanged, .identityMissing: true
        case .server(let code):
            ["authentication_required", "account_unavailable", "account_deleting", "account_deleted"].contains(code)
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "Social riding is not configured for this build.")
        case .signedOut: String(localized: "Sign in to use social riding.")
        case .cancelled: String(localized: "Sign-in was cancelled.")
        case .accountChanged: String(localized: "Your account changed. Try again.")
        case .invalidResponse: String(localized: "Bicino returned an invalid response.")
        case .identityMissing: String(localized: "This Bicino sign-in is no longer available.")
        case .server(let code): code.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

@MainActor
protocol SocialAuthenticating: AnyObject {
    var generation: UUID { get }
    func token(forceRefresh: Bool) async throws -> String
}

@MainActor
protocol SocialSocket: AnyObject {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func receive() async throws -> URLSessionWebSocketTask.Message
}
extension URLSessionWebSocketTask: SocialSocket {}

nonisolated struct SocialTimedResponse: Sendable {
    let data: Data
    let startedAt: ContinuousClock.Instant
}

@MainActor
protocol SocialRideNetworking {
    func request(_ path: String, method: String, body: Data?, contentType: String, query: [URLQueryItem]) async throws -> Data
    func timedRequest(_ path: String, method: String, body: Data?, contentType: String, query: [URLQueryItem]) async throws -> SocialTimedResponse
    func socket(rideID: String) async throws -> any SocialSocket
}

/// Requests authorized by a secret in their body instead of an account token:
/// releasing this installation's push binding and confirming a deletion receipt.
/// They must work after sign-out, forced sign-out or account deletion.
@MainActor
protocol SocialAnonymousNetworking: AnyObject {
    func anonymousRequest(_ path: String, body: Data) async throws -> Data
}

extension SocialRideNetworking {
    func timedRequest(_ path: String, method: String, body: Data?, contentType: String, query: [URLQueryItem]) async throws -> SocialTimedResponse {
        let startedAt = ContinuousClock.now
        let data = try await request(path, method: method, body: body, contentType: contentType, query: query)
        return SocialTimedResponse(data: data, startedAt: startedAt)
    }

    func json(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        try await timedJSON(path, method: method, body: body).value
    }

    func timedJSON(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (value: [String: Any], startedAt: ContinuousClock.Instant) {
        let encoded = try body.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        let response = try await timedRequest(path, method: method, body: encoded, contentType: "application/json", query: [])
        guard let value = try JSONSerialization.jsonObject(with: response.data) as? [String: Any] else { throw SocialFailure.invalidResponse }
        return (value, response.startedAt)
    }
}


@MainActor
final class BicinoSocialClient: SocialRideNetworking, SocialAnonymousNetworking {
    let session: any SocialAuthenticating
    let urlSession: URLSession
    let baseURL: URL?

    init(session: any SocialAuthenticating, baseURL: URL?, urlSession: URLSession? = nil) {
        self.session = session
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 20
        self.urlSession = urlSession ?? URLSession(configuration: configuration, delegate: SocialRedirectPolicy(), delegateQueue: nil)
        self.baseURL = baseURL
    }

    func request(_ path: String, method: String = "GET", body: Data? = nil,
                 contentType: String = "application/json", query: [URLQueryItem] = []) async throws -> Data {
        try await timedRequest(path, method: method, body: body, contentType: contentType, query: query).data
    }

    func timedRequest(_ path: String, method: String = "GET", body: Data? = nil,
                      contentType: String = "application/json", query: [URLQueryItem] = []) async throws -> SocialTimedResponse {
        guard let baseURL, baseURL.scheme == "https", !path.contains(".."), !path.contains(":") else {
            throw SocialFailure.unavailable
        }
        let expected = session.generation
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw SocialFailure.invalidResponse }
        let key = UUID().uuidString
        var refreshed = false, forceRefresh = false, transportRetried = false
        var requestStartedAt: ContinuousClock.Instant?
        while true {
            guard expected == session.generation else { throw SocialFailure.accountChanged }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.setValue("Bearer \(try await session.token(forceRefresh: forceRefresh))", forHTTPHeaderField: "Authorization")
            guard expected == session.generation else { throw SocialFailure.accountChanged }
            forceRefresh = false
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.setValue(key, forHTTPHeaderField: "Idempotency-Key")
            let attemptStartedAt = ContinuousClock.now
            // Every GET executes fresh on the server; a transport retry of a
            // mutation may replay an earlier idempotent response, so keep its
            // first accepted-attempt clock.
            if method == "GET" || requestStartedAt == nil {
                requestStartedAt = attemptStartedAt
            }
            let data: Data
            let response: URLResponse
            do { (data, response) = try await urlSession.data(for: request) }
            catch let error as URLError {
                // State packets have their own monotonic delivery contract. Other
                // mutations use this same operation key after an ambiguous loss.
                if !transportRetried, method == "GET" || !path.hasSuffix("/state"),
                   [.timedOut, .networkConnectionLost].contains(error.code) {
                    transportRetried = true
                    continue
                }
                throw error
            }
            guard expected == session.generation else { throw SocialFailure.accountChanged }
            if (response as? HTTPURLResponse)?.statusCode == 401 && !refreshed {
                refreshed = true; forceRefresh = true
                if !transportRetried { requestStartedAt = nil }
                continue
            }
            return SocialTimedResponse(
                data: try Self.payload(data, response),
                startedAt: requestStartedAt ?? attemptStartedAt
            )
        }
    }

    func anonymousRequest(_ path: String, body: Data) async throws -> Data {
        guard let baseURL, baseURL.scheme == "https", !path.contains(".."), !path.contains(":") else {
            throw SocialFailure.unavailable
        }
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // No Authorization header: the body secret is the only authority, and these
        // idempotent requests may retry once after an ambiguous transport loss.
        for attempt in 0...1 {
            do {
                let (data, response) = try await urlSession.data(for: request)
                return try Self.payload(data, response)
            } catch let error as URLError where attempt == 0 && [.timedOut, .networkConnectionLost].contains(error.code) {
                continue
            }
        }
        throw SocialFailure.invalidResponse
    }

    private static func payload(_ data: Data, _ response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse, data.count <= 16 * 1024 * 1024 else {
            throw SocialFailure.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
            throw SocialFailure.server(code ?? "service_unavailable")
        }
        return data
    }

    func json(_ path: String, method: String = "GET", body: [String: Any]? = nil,
              query: [URLQueryItem] = []) async throws -> [String: Any] {
        let encoded = try body.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        let data = try await request(path, method: method, body: encoded, query: query)
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SocialFailure.invalidResponse
        }
        return value
    }

    func socket(rideID: String) async throws -> any SocialSocket {
        guard let baseURL else { throw SocialFailure.unavailable }
        var components = URLComponents(url: baseURL.appendingPathComponent("group-rides/\(rideID)/live"), resolvingAgainstBaseURL: false)!
        components.scheme = "wss"
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(try await session.token(forceRefresh: false))", forHTTPHeaderField: "Authorization")
        return urlSession.webSocketTask(with: request)
    }
}

private final class SocialRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward a person token to an object store, provider, or other origin.
        completionHandler(nil)
    }
}
