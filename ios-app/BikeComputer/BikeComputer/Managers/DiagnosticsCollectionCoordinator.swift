import Combine
import CryptoKit
import Foundation

/// App-owned collection lifetime. Views observe this job; leaving Settings
/// cannot cancel or destroy its progress. Re-entry after suspension reuses the
/// exact persisted cutoff and revalidates cached bytes before declaring success.
@MainActor
final class DiagnosticsCollectionCoordinator: ObservableObject {
    static let shared = DiagnosticsCollectionCoordinator()
    @Published private(set) var isRunning = false
    @Published private(set) var status = String(localized: "No collection requested.")
    @Published private(set) var manifest: DiagnosticsAcquisitionManifest?
    @Published private(set) var automaticPostRideCollection = UserDefaults.standard.bool(forKey: "diagnostics.post-ride-collection.v2")
    private weak var recorder: RideDiagnosticsRecorder?
    private weak var bleManager: BLEManager?
    private var task: Task<Void, Never>?
    private var canCollect: () -> Bool = { false }
    private var automaticRetryAllowed = true
    private var userCancelled = false
    private var restoreFinished = false
    private var restoreStarted = false
    private var restoreFailed = false
    private var selectionTask: Task<Void, Never>?
    private var operationGeneration: UInt64 = 0
    private var lastResumeBlockReason: String?
    private var rideActivity: RideDiagnosticsRideLifecyclePolicy.Activity = .idle
    private var deleting = false
    private struct RideContext {
        let requestID: UUID
        let captureID: UUID
        let deviceDigest: String
    }
    // Original authenticated identities, retained even after BLE disconnects.
    // A ride may span capture rotations or deliberately change bike computers.
    private var rideContexts: [String: RideContext] = [:]
    private var rideJournalTask: Task<Void, Never>?
    private var rideJournalGeneration: UInt64 = 0
    let store: DiagnosticsAcquisitionStore
    let root: URL

    private init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BicinoDiagnosticsAcquisitions/v2", isDirectory: true)
        store = DiagnosticsAcquisitionStore(root: root)
    }

    func configure(recorder: RideDiagnosticsRecorder, bleManager: BLEManager,
                   canCollect: @escaping () -> Bool) {
        self.recorder = recorder
        self.bleManager = bleManager
        self.canCollect = canCollect
        guard !restoreStarted else { return }
        restoreStarted = true
        let generation = operationGeneration
        Task { [weak self] in
            guard let self else { return }
            do {
                let restored = try await store.manifests().first(where: { $0.phase.canResumeAutomatically })
                guard generation == operationGeneration, !deleting else { restoreFinished = true; return }
                manifest = restored
                if manifest?.failureCode == "cache_full" {
                    status = DiagnosticsAcquisitionFailureReporting.status(for: DiagnosticsAcquisitionStore.Failure.storageFull)
                } else if manifest != nil {
                    status = String(localized: "Interrupted collection retained; waiting for the original device.")
                }
                restoreFinished = true
                resumeIfPossible()
            } catch {
                status = String(localized: "The collection journal cannot be read. Existing evidence was left unchanged.")
                restoreFailed = true
                automaticRetryAllowed = false
                restoreFinished = true
            }
        }
    }

    var allowsNonRidingDiagnostics: Bool { canCollect() }

    func setAutomaticPostRideCollection(_ enabled: Bool) {
        automaticPostRideCollection = enabled
        UserDefaults.standard.set(enabled, forKey: "diagnostics.post-ride-collection.v2")
        if enabled {
            observeConnectedDeviceDuringRide()
            resumeIfPossible()
        }
    }

    func observeConnectedDeviceDuringRide() {
        if rideActivity == .riding { observeRide(.riding) }
    }

    /// Called for ride transitions and authenticated reconnect/capture changes.
    /// Recording itself never depends on this opt-in delivery convenience.
    func observeRide(_ activity: RideDiagnosticsRideLifecyclePolicy.Activity) {
        guard !deleting else { return }
        let previousActivity = rideActivity
        rideActivity = activity
        if activity != .idle {
            if previousActivity == .idle {
                operationGeneration &+= 1
                selectionTask?.cancel()
                if isRunning {
                    status = String(localized: "Pausing collection for the ride; partial evidence will be retained.")
                    task?.cancel()
                }
            }
            guard activity == .riding, automaticPostRideCollection,
                  let recorder, let bleManager,
                  bleManager.isNavigationReady, let device = bleManager.connectedDeviceID,
                  let capture = recorder.currentCaptureID else { return }
            let digest = recorder.deviceDigest(for: device)
            let key = digest + ":" + capture.uuidString
            guard rideContexts[key] == nil else { return }
            guard rideContexts.count < 8 else {
                status = String(localized: "Post-ride queue reached its eight-context limit. Other logs remain available for manual collection.")
                return
            }
            rideContexts[key] = RideContext(requestID: UUID(), captureID: capture, deviceDigest: digest)
            return
        }
        guard previousActivity != .idle else { return }
        // A manual job paused by riding must resume even when automatic
        // post-ride capture is disabled and there are no new ride contexts.
        // The caller may be inside Published.willSet: defer the canCollect
        // reread until navigation/workout state has actually been committed.
        Task { [weak self] in self?.resumeIfPossible() }
        let contexts = Array(rideContexts.values).sorted { $0.requestID.uuidString < $1.requestID.uuidString }
        rideContexts.removeAll()
        guard !contexts.isEmpty else { return }
        let preceding = rideJournalTask
        rideJournalGeneration &+= 1
        let generation = rideJournalGeneration
        rideJournalTask = Task { [weak self] in
            await preceding?.value
            guard let self else { return }
            defer { if rideJournalGeneration == generation { rideJournalTask = nil } }
            var appEvidence: ((UUID) async throws -> DiagnosticsAppSnapshot)?
            if let recorder {
                appEvidence = { try await recorder.appEvidenceSnapshot(captureID: $0) }
            }
            let journaled: (queued: Int, failures: [DiagnosticsPostRideJournal.Failure])
            do {
                journaled = try await DiagnosticsPostRideJournal.enqueue(contexts.map {
                    DiagnosticsPostRideJournal.Request(id: $0.requestID, captureID: $0.captureID,
                                                       deviceDigest: $0.deviceDigest)
                }, store: store, appEvidence: appEvidence)
            } catch {
                status = String(localized: "Collection journal write failed; completeness is unknown.")
                automaticRetryAllowed = false
                return
            }
            for failure in journaled.failures {
                recorder?.record(level: .warning, category: .transfer, event: "diagnostics_download_failed",
                    fields: DiagnosticsAcquisitionFailureReporting.fields(for: failure.error,
                        acquisitionID: failure.requestID, phase: failure.requestID == nil ? "request" : "app_evidence"))
            }
            if let failure = journaled.failures.last {
                status = DiagnosticsAcquisitionFailureReporting.status(for: failure.error)
            } else if !isRunning {
                status = String(localized: "Post-ride collection queued durably; waiting for the original device and a non-riding foreground session.")
            }
            // Enqueuing new work is deliberate; failed attempts otherwise
            // remain stopped until a manual retry, not a Wi-Fi retry loop.
            if journaled.queued > 0 {
                automaticRetryAllowed = true
                if automaticPostRideCollection { resumeIfPossible() }
            }
        }
    }

    private func recordResumeDeferral(_ reason: String) {
        guard let manifest, !manifest.deliveryComplete,
              lastResumeBlockReason != reason else { return }
        lastResumeBlockReason = reason
        recorder?.record(category: .transfer, event: "diagnostics_resume_deferred", fields: [
            "operationId": manifest.id.uuidString.lowercased(),
            "phase": manifest.phase.rawValue,
            "reason": reason,
        ])
    }

    func resumeIfPossible() {
        guard !deleting else { return }
        guard restoreFinished else { recordResumeDeferral("journal_loading"); return }
        guard !restoreFailed else { recordResumeDeferral("journal_failed"); return }
        guard automaticRetryAllowed else { recordResumeDeferral("manual_retry_required"); return }
        guard !isRunning else { recordResumeDeferral("collection_running"); return }
        guard selectionTask == nil else { recordResumeDeferral("selection_running"); return }
        guard canCollect() else { recordResumeDeferral("riding_or_background"); return }
        guard let recorder, let bleManager, bleManager.isNavigationReady,
              let deviceID = bleManager.connectedDeviceID else { recordResumeDeferral("original_device_not_ready"); return }
        guard bleManager.supportsRideDiagnostics else { recordResumeDeferral("logging_capability_not_ready"); return }
        lastResumeBlockReason = nil
        let digest = recorder.deviceDigest(for: deviceID)
        let generation = operationGeneration
        selectionTask = Task { [weak self] in
            guard let self else { return }
            defer { selectionTask = nil }
            do {
                let entries = try await store.manifests()
                guard generation == operationGeneration else { recordResumeDeferral("selection_superseded"); return }
                guard !isRunning else { recordResumeDeferral("collection_running"); return }
                guard canCollect() else { recordResumeDeferral("riding_or_background"); return }
                guard bleManager.connectedDeviceID == deviceID else { recordResumeDeferral("original_device_changed"); return }
                // A completed/cancelled job never opens a new inventory. Only
                // independently persisted pending work can become runnable.
                guard let pending = entries.first(where: {
                    $0.canResumeAutomatically(postRideEnabled: automaticPostRideCollection) && $0.deviceDigest == digest
                }) else { recordResumeDeferral("no_eligible_original_device_job"); return }
                recorder.record(category: .transfer, event: "diagnostics_resume_selected", fields: [
                    "operationId": pending.id.uuidString.lowercased(),
                    "phase": pending.phase.rawValue,
                    "origin": pending.origin?.rawValue ?? "manual",
                    "reason": pending.failureCode ?? "pending",
                ])
                manifest = pending
                start(newCutoff: false, automatic: true)
            } catch {
                status = String(localized: "The collection journal cannot be read. No automatic transfer started.")
                automaticRetryAllowed = false
            }
        }
    }

    func start(newCutoff: Bool = false, automatic: Bool = false) {
        guard !deleting else { return }
        guard restoreFinished, !restoreFailed else {
            if !automatic { status = String(localized: "Collection journal is not ready. Existing evidence was left unchanged.") }
            return
        }
        guard !isRunning, let recorder, let bleManager else { return }
        if automatic, manifest?.canResumeAutomatically(postRideEnabled: automaticPostRideCollection) != true { return }
        guard canCollect(), bleManager.isNavigationReady, bleManager.supportsRideDiagnostics,
              let deviceID = bleManager.connectedDeviceID else {
            if automatic { recordResumeDeferral("collection_conditions_not_ready") }
            if !automatic { status = String(localized: "Stop the ride and connect the original Bicino before collecting.") }
            return
        }
        let digest = recorder.deviceDigest(for: deviceID)
        if let manifest, !manifest.deliveryComplete, !newCutoff,
           manifest.deviceDigest != digest {
            status = String(localized: "Waiting for the device that owns this collection.")
            return
        }
        operationGeneration &+= 1
        isRunning = true
        userCancelled = false
        automaticRetryAllowed = !automatic // one retry per foreground/reconnect; no network retry storm
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                isRunning = false
                task = nil
                // Riding may already have ended while transport cleanup was
                // draining. Advance only eligible persisted jobs; retry and
                // cancellation guards still prevent an error retry loop.
                resumeIfPossible()
            }
            var acquisitionID: UUID?
            var failurePhase = "request"
            do {
                if manifest == nil || manifest?.deliveryComplete == true || newCutoff {
                    manifest = try await store.create(deviceDigest: digest, captureID: recorder.currentCaptureID)
                }
                guard let id = manifest?.id else { return }
                acquisitionID = id
                failurePhase = "app_evidence"
                if manifest?.appEvidence == nil, let capture = manifest?.captureID {
                    let snapshot = try await recorder.appEvidenceSnapshot(captureID: capture)
                    try await store.retainAppEvidence(id, chunks: snapshot.chunks,
                                                      omittedCaptureChunks: snapshot.omittedCaptureChunks)
                    manifest = try await store.load(id)
                }
                try Task.checkCancellation()
                guard canCollect(), bleManager.connectedDeviceID == deviceID,
                      bleManager.isNavigationReady else {
                    throw RideDiagnosticsError.unavailable(String(localized: "Collection conditions changed while saving capture evidence."))
                }
                failurePhase = "device_download"
                _ = try await DeviceDiagnosticsTransferManager().downloadDeviceLogs(
                    bleManager: bleManager, recorder: recorder,
                    acquisitionStore: store, acquisitionID: id,
                    status: { [weak self] in self?.status = $0 })
                manifest = try await store.load(id)
                automaticRetryAllowed = true
                status = String(localized: "Device evidence verified for the saved cutoff. Export the support bundle for Codex.")
            } catch {
                let failure = error
                if failurePhase != "device_download" {
                    recorder.record(level: .warning, category: .transfer, event: "diagnostics_download_failed",
                        fields: DiagnosticsAcquisitionFailureReporting.fields(for: failure,
                            acquisitionID: acquisitionID, phase: failurePhase))
                }
                if let id = acquisitionID {
                    do {
                        try await store.interrupt(id, cancelled: Task.isCancelled && userCancelled,
                            code: Task.isCancelled ? (userCancelled ? "cancelled" : "ride_started")
                                : DiagnosticsAcquisitionFailureReporting.code(for: failure))
                        manifest = try await store.load(id)
                    } catch {
                        status = String(localized: "Collection journal write failed; completeness is unknown.")
                        automaticRetryAllowed = false
                        return
                    }
                }
                status = manifest?.deliveryComplete == true
                    && DiagnosticsAcquisitionFailureReporting.code(for: failure) != "cache_full"
                    ? String(localized: "Evidence was verified, but transfer cleanup needs attention. Reconnect before another operation.")
                    : DiagnosticsAcquisitionFailureReporting.status(for: failure)
                // A ride interruption is resumable when riding stops; an
                // explicit cancellation or transport error requires user retry.
                automaticRetryAllowed = Task.isCancelled && !userCancelled
            }
        }
    }

    /// One portable handoff wraps the byte-for-byte v1 bundle and acquisition
    /// receipts. The v1 reader remains supported; the v2 CLI independently checks
    /// receipt claims against actual archive bytes before reporting completeness.
    func exportForCodex(recorder: RideDiagnosticsRecorder, requiring acquisitionID: UUID? = nil) async throws -> URL {
        guard !deleting else { throw CancellationError() }
        // Export the selected immutable cutoff, including partial evidence.
        // Broad recorder history is a separate export when no cutoff is selected.
        let selectedID = acquisitionID ?? manifest?.id
        let snapshot = try await store.exportSnapshot(acquisitionID: selectedID)
        if let acquisitionID, !snapshot.manifests.contains(where: { $0.id == acquisitionID && $0.deliveryComplete }) {
            throw DiagnosticsAcquisitionStore.Failure.invalidManifest
        }
        let evidenceURL: URL
        let acquisitions: [DiagnosticsAcquisitionManifest]
        if snapshot.manifests.isEmpty {
            acquisitions = []
            evidenceURL = try await recorder.exportBundleAsync()
        } else {
            (evidenceURL, acquisitions) = try await recorder.exportAcquisitionBundleAsync(manifests: snapshot.manifests,
                deviceChunks: snapshot.chunks, appChunks: snapshot.appChunks)
        }
        defer { try? FileManager.default.removeItem(at: evidenceURL) }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("bicino-diagnostics-\(UUID().uuidString).zip")
        return try await Task.detached(priority: .utility) {
            defer { try? FileManager.default.removeItem(at: evidenceURL) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let evidence = try Data(contentsOf: evidenceURL, options: [.mappedIfSafe])
            let digest = SHA256.hash(data: evidence).map { String(format: "%02x", $0) }.joined()
            let manifest: [String: Any] = [
                "schema": 2, "eventFormatSchema": 1, "registryDigest": DiagnosticsSchema.digest,
                "evidenceArchive": "evidence-v1.zip", "evidenceSha256": digest,
                "acquisitions": acquisitions.map { "acquisitions/\($0.id.uuidString.lowercased()).json" },
                "privacy": "diagnostic-no-raw-payloads",
            ]
            var entries: [(String, Data)] = [
                ("manifest.json", try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])),
                ("evidence-v1.zip", evidence),
            ]
            for acquisition in acquisitions {
                entries.append(("acquisitions/\(acquisition.id.uuidString.lowercased()).json",
                    try encoder.encode(acquisition.portableReceipt)))
            }
            let checksums = entries.map { path, data in
                "\(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())  \(path)\n"
            }.joined()
            entries.append(("checksums.sha256", Data(checksums.utf8)))
            do {
                try RideDiagnosticsStoredZipWriter.write(entries: entries, to: output)
                return output
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw error
            }
        }.value
    }

    func deleteRetainedDiagnostics(recorder: RideDiagnosticsRecorder) async throws {
        guard !deleting else { throw CancellationError() }
        deleting = true
        defer {
            deleting = false
            DiagnosticsBrokerClient.shared.resumeAfterDeletion()
        }
        operationGeneration &+= 1
        selectionTask?.cancel(); rideJournalTask?.cancel(); task?.cancel()
        await DiagnosticsBrokerClient.shared.suspendForDeletion()
        await selectionTask?.value
        await rideJournalTask?.value
        await task?.value
        try DiagnosticsBrokerClient.shared.deleteRetainedHandoffs()
        try await store.deleteAll()
        try recorder.deleteLocalLogs()
        manifest = nil
        rideContexts.removeAll()
        status = String(localized: "Retained iPhone diagnostics, acquisition cache and pending handoffs deleted.")
    }

    func releaseIncompleteCollection() {
        guard !isRunning, !deleting, let id = manifest?.id, manifest?.deliveryComplete != true else { return }
        isRunning = true
        task = Task { [weak self] in
            guard let self else { return }
            defer { isRunning = false; task = nil }
            do {
                try Task.checkCancellation()
                try await store.interrupt(id, cancelled: true, code: "cancelled")
                manifest = try await store.load(id)
                status = String(localized: "Collection released. Saved evidence remains exportable until cache reclamation. Start a new cutoff to collect again.")
            } catch { status = error.localizedDescription }
        }
    }

    func cancel() {
        userCancelled = true
        operationGeneration &+= 1
        selectionTask?.cancel()
        automaticRetryAllowed = false
        status = String(localized: "Cancelling collection and releasing its transport…")
        task?.cancel()
    }
}
