import SwiftUI

private struct KomootServiceKey: EnvironmentKey {
    static let defaultValue: BicinoServiceSession? = nil
}

extension EnvironmentValues {
    var komootService: BicinoServiceSession? {
        get { self[KomootServiceKey.self] }
        set { self[KomootServiceKey.self] = newValue }
    }
}

private struct KomootDeviceCode: Decodable {
    let userCode: String
    let interval: Int
    let expiresIn: Int
}

private struct KomootConnection: Decodable {
    let connected: Bool
}

private struct KomootImportFailure: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

@MainActor
struct KomootRouteImportView: View {
    let service: BicinoServiceSession
    let onPreview: (OfflineRouteSaveDraft) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var failure: String?
    @State private var needsConnection = false
    @State private var connected = false
    @State private var challenge: KomootDeviceCode?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Komoot tour link") {
                    TextField("Paste a tour link", text: $link)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Preview route") { Task { await importRoute() } }
                        .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .disabled(busy || challenge != nil)
                if let challenge {
                    Section("Connect to Komoot") {
                        Text("Enter this code on Komoot, then return to Bicino.")
                        Text(challenge.userCode).font(.headline.monospaced()).textSelection(.enabled)
                        Link("Open Komoot", destination: URL(string: "https://komoot.com/devices")!)
                        Button("Cancel connection") { self.challenge = nil }
                    }
                } else if needsConnection {
                    Button("Connect to Komoot") { Task { await startConnection() } }.disabled(busy)
                } else if connected {
                    Button("Disconnect Komoot") { Task { await disconnect() } }.disabled(busy)
                }
                if busy { ProgressView() }
                if let failure { Text(failure).foregroundStyle(.secondary) }
            }
            .navigationTitle("Import from Komoot")
            .toolbar { Button("Close") { dismiss() } }
            .task {
                if let data = try? await request("connection", method: "GET"),
                   let status = try? JSONDecoder().decode(KomootConnection.self, from: data) {
                    connected = status.connected
                }
            }
            .task(id: challenge?.userCode) {
                if let challenge { await awaitApproval(challenge) }
            }
        }
    }

    private func request(_ path: String, method: String = "POST", body: Data? = nil) async throws -> Data {
        for retry in [false, true] {
            var req = try await service.authenticatedRequest(
                path: "/v1/integrations/komoot/" + path, method: method, refreshCredential: retry
            )
            req.httpBody = body
            if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            let (data, response) = try await service.urlSession.data(for: req)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 401 && !retry { continue }
            guard (200..<300).contains(http.statusCode) else {
                let error = try? JSONDecoder().decode([String: String].self, from: data)
                throw KomootImportFailure(status: http.statusCode, message: error?["detail"] ?? String(localized: "Komoot import is unavailable."))
            }
            return data
        }
        throw URLError(.userAuthenticationRequired)
    }

    private func importRoute() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        do {
            let body = try JSONEncoder().encode(["link": link])
            let data = try await request("routes/import", body: body)
            let draft = try OfflineRouteSaveDraft.gpx(data: data, fileName: "Komoot route.gpx", now: Date())
            onPreview(draft)
            needsConnection = false
        } catch {
            needsConnection = (error as? KomootImportFailure)?.status == 409
            failure = error.localizedDescription
        }
    }

    private func startConnection() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try await request("connection/start")
            let code = try JSONDecoder().decode(KomootDeviceCode.self, from: data)
            guard (1...3600).contains(code.interval), (1...86400).contains(code.expiresIn) else {
                throw URLError(.badServerResponse)
            }
            failure = nil
            challenge = code
        } catch { failure = error.localizedDescription }
    }

    private func awaitApproval(_ code: KomootDeviceCode) async {
        let deadline = Date().addingTimeInterval(TimeInterval(code.expiresIn))
        do {
            while Date() < deadline {
                try await Task.sleep(for: .seconds(code.interval))
                let data = try await request("connection/poll")
                guard try JSONDecoder().decode(KomootConnection.self, from: data).connected else { continue }
                try Task.checkCancellation()
                connected = true
                needsConnection = false
                // Keep this task alive until the import request has completed.
                await importRoute()
                challenge = nil
                return
            }
            failure = String(localized: "The connection code expired. Connect again.")
        } catch {
            if Task.isCancelled { return }
            failure = error.localizedDescription
        }
        challenge = nil
    }

    private func disconnect() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await request("connection", method: "DELETE")
            connected = false
            failure = nil
        } catch { failure = error.localizedDescription }
    }
}
