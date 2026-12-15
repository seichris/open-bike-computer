//
//  RideDiagnosticsSettingsView.swift
//  BikeComputer
//

import SwiftUI
import UniformTypeIdentifiers

struct RideDiagnosticsSettingsView: View {
    @ObservedObject var recorder: RideDiagnosticsRecorder
    @EnvironmentObject private var bleManager: BLEManager
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIssue: RideIssueCode = .other
    @State private var diagnosticDomain = "ble"
    @State private var diagnosticLevel: UInt32 = 1
    @ObservedObject private var broker = DiagnosticsBrokerClient.shared
    @State private var importingPairing = false
    @State private var exportURL: URL?
    @State private var statusMessage: String?
    @State private var showingDeleteConfirmation = false
    @ObservedObject private var collection = DiagnosticsCollectionCoordinator.shared
    @State private var isExporting = false
    @State private var localMarkerStatus: String?
    @State private var deviceMarkerStatus: String?
    @State private var deviceMarkerIncidentID: UUID?
    @State private var exportTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                LabeledContent("Recording") {
                    Text(recorder.lastError == nil ? "Healthy" : "Needs attention")
                        .foregroundStyle(recorder.lastError == nil ? .green : .orange)
                }
                LabeledContent("Retained size") {
                    Text(ByteCountFormatter.string(
                        fromByteCount: Int64(recorder.retainedBytes),
                        countStyle: .file
                    ))
                }
                LabeledContent("Dropped events") {
                    Text(String(recorder.droppedEventCount))
                }
                LabeledContent("Oldest retained") {
                    Text(recorder.oldestRetainedAt?.formatted(
                        date: .abbreviated,
                        time: .shortened
                    ) ?? String(localized: "None"))
                }
                LabeledContent("Newest retained") {
                    Text(recorder.newestRetainedAt?.formatted(
                        date: .abbreviated,
                        time: .shortened
                    ) ?? String(localized: "None"))
                }
                LabeledContent("Connected Bicino") {
                    Text(deviceDiagnosticsSupportLabel)
                        .foregroundStyle(
                            bleManager.supportsRideDiagnostics ? .green : .secondary
                        )
                }
                LabeledContent("Last device import") {
                    Text(recorder.lastDeviceImportAt?.formatted(
                        date: .abbreviated,
                        time: .shortened
                    ) ?? String(localized: "Never"))
                }
                if let error = recorder.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Recording health")
            } footer: {
                Text("Logs are retained on this iPhone for up to 14 days, 20 captures, or 50 MiB. At the size limit, the oldest chunks are overwritten to keep recording the latest events, including during a long ride. Export important evidence before it ages out.")
            }

            Section {
                Picker("Issue type", selection: $selectedIssue) {
                    ForEach(RideIssueCode.allCases) { issue in
                        Text(issue.title).tag(issue)
                    }
                }
                Button {
                    let incidentID = UUID()
                    guard recorder.markIssue(selectedIssue, incidentID: incidentID) else {
                        localMarkerStatus = String(localized: "Failed")
                        deviceMarkerIncidentID = nil
                        deviceMarkerStatus = String(localized: "Not attempted")
                        statusMessage = String(localized: "The issue marker could not be saved on this iPhone.")
                        return
                    }
                    localMarkerStatus = String(localized: "Saved")
                    let deviceMarked = bleManager.sendDiagnosticsIssueMarker(selectedIssue, incidentID: incidentID)
                    deviceMarkerIncidentID = deviceMarked ? incidentID : nil
                    deviceMarkerStatus = deviceMarked ? nil : String(localized: "Failed — device not ready")
                    statusMessage = deviceMarked
                        ? String(localized: "Issue marker saved on the iPhone and queued for Bicino.")
                        : String(localized: "Issue marker saved on this iPhone; Bicino was not ready.")
                } label: {
                    Label("Mark Issue Now", systemImage: "flag.fill")
                }
                if let localMarkerStatus {
                    LabeledContent("iPhone marker", value: localMarkerStatus)
                }
                if let markerDeliveryStatus = deviceMarkerDeliveryStatus {
                    LabeledContent("Bicino marker", value: markerDeliveryStatus)
                }
            } header: {
                Text("Issue marker")
            } footer: {
                Text("Choose a predefined category so the marker cannot capture private free-form notes.")
            }

            Section {
                Picker("Subsystem", selection: $diagnosticDomain) {
                    ForEach(DiagnosticsSchema.domains.filter {
                        DiagnosticsSchema.mask(for: $0) & DiagnosticsSchema.instrumentedMask != 0
                    }, id: \.self) { Text($0).tag($0) }
                }
                Picker("Detail", selection: $diagnosticLevel) {
                    Text("Debug").tag(UInt32(1))
                    Text("Trace").tag(UInt32(0))
                }
                Button("Record Subsystem for One Hour") {
                    if let policy = recorder.beginTargetedCapture(
                        mask: DiagnosticsSchema.mask(for: diagnosticDomain),
                        minimumLevel: diagnosticLevel, seconds: 3600,
                        budgetBytes: 8 * 1024 * 1024) {
                        _ = bleManager.sendDiagnosticsCapturePolicy(policy)
                    }
                }
                if let requested = recorder.runtimeCapturePolicy {
                    Text("iPhone journal policy requested for \(requested.durationSeconds / 60) minutes; 8 MiB trace budget.")
                    Text(bleManager.diagnosticsCaptureStatus?.acknowledges(requested) == true
                        ? "Bicino acknowledged the same capture and policy."
                        : "Bicino has not acknowledged this policy. iPhone recording is independent.")
                    if bleManager.diagnosticsCaptureStatus != nil {
                        Button("Retry Policy on Bicino") {
                            _ = bleManager.sendDiagnosticsCapturePolicy(requested)
                        }
                    }
                }
            } header: {
                Text("Targeted diagnostics")
            } footer: {
                Text("Only compiled, privacy-safe events are recorded. Info and critical baseline events stay enabled. This does not enable raw sensors, credentials or route coordinates.")
            }

            Section {
                Toggle("Detailed Ride Trace", isOn: detailedTraceBinding)
                    .disabled(
                        !bleManager.supportsDetailedRideDiagnostics &&
                            !recorder.detailedTraceEnabled
                    )
                if recorder.detailedTraceEnabled,
                   let expiry = recorder.detailedTraceExpiresAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(
                            0,
                            Int(expiry.timeIntervalSince(context.date).rounded(.up))
                        )
                        Text("Remaining: \(formatRemaining(seconds: remaining)).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Optional detailed capture")
            } footer: {
                Text(bleManager.supportsDetailedRideDiagnostics
                    ? "Adds normalized ride-automation decisions for one ride, for up to four hours. It never records coordinates, route text, health values, or raw sensors."
                    : "Detailed ride-automation capture requires development firmware. Standard privacy-safe diagnostics remain active.")
            }

            Section {
                Toggle("Collect Device Logs After Rides", isOn: Binding(
                    get: { collection.automaticPostRideCollection },
                    set: { collection.setAutomaticPostRideCollection($0) }))
                Text("Opt in to save post-ride requests for the original Bicino. Retrieval may switch Wi-Fi, only while the app is active and you are not riding. Pending logs remain subject to retention.")
                    .font(.footnote)
                Button {
                    collection.start()
                } label: {
                    Label("Download Device Logs", systemImage: "arrow.down.doc")
                }
                .disabled(
                    collection.isRunning || !bleManager.isNavigationReady ||
                        !bleManager.supportsRideDiagnostics
                )
                if collection.isRunning {
                    Button("Cancel Device Download", role: .cancel) {
                        statusMessage = String(localized: "Cancelling device log download…")
                        collection.cancel()
                    }
                }
                Text(collection.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let manifest = collection.manifest {
                    LabeledContent("Collection requested", value: manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if manifest.indexData != nil {
                        LabeledContent("Verified chunks", value: "\(manifest.verified.count) / \(manifest.expected.count)")
                        LabeledContent("Delivery", value: manifest.deliveryComplete ? String(localized: "Complete") : String(localized: "Incomplete"))
                    }
                    firmwareEvidenceRows(manifest)
                    Text("Recording coverage is evaluated separately by the host validator.")
                        .font(.footnote)
                    if !collection.isRunning && !manifest.deliveryComplete {
                        Button("Export Partial Evidence") { exportSupportBundle() }
                        Button("Release Incomplete Collection") { collection.releaseIncompleteCollection() }
                        Button("Start New Collection Cutoff") { collection.start(newCutoff: true) }
                    }
                }
                Button {
                    exportSupportBundle()
                } label: {
                    if isExporting {
                        HStack {
                            ProgressView()
                            Text("Preparing Support Bundle…")
                        }
                    } else {
                        Label(collection.manifest == nil ? "Export Support Bundle" : "Export Selected Collection", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(isExporting)
                Text("Collection exports contain the saved inventory. Export recorder history separately for newer iPhone events.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Export Recorder History") { exportSupportBundle(recorderHistoryOnly: true) }
                    .disabled(isExporting)
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share Latest Export", systemImage: "square.and.arrow.up.circle")
                    }
                }
                if let statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Mac handoff")
            } footer: {
                Text("The export is a stored ZIP with hashes and raw JSONL chunks. The repository validator can produce a correlated timeline.")
            }

            Section {
                Text(broker.status).font(.footnote)
                Button("Pair Mac from Configuration File") { importingPairing = true }
                if broker.isPaired {
                    Button("Queue Handoff to Mac") { broker.enqueueExport(acquisitionID: nil) }
                    Button("Unpair Mac", role: .destructive) {
                        Task {
                            do { try await broker.unpair() }
                            catch { statusMessage = String(localized: "Mac pairing could not be removed.") }
                        }
                    }
                }
            } header: { Text("Codex handoff") }
            footer: {
                Text("Pair only with your own Mac. Import an enrollment file once to stay paired until you unpair or revoke it. The Mac may request privacy-safe captures and receive bundles on your private LAN while the app is active. No reset, flash, raw payloads or arbitrary commands are allowed. Recording works without the Mac.")
            }

            Section {
                Button("Delete iPhone Logs", role: .destructive) {
                    showingDeleteConfirmation = true
                }
                .disabled(collection.isRunning || isExporting)
            } footer: {
                Text("Already-exported files are unaffected. Device-side chunks age out under their own retention policy.")
            }
        }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.json]) { result in
            do { try broker.pair(from: result.get()) }
            catch { statusMessage = String(localized: "The pairing file is invalid, expired or unavailable. No credentials were sent.") }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Delete all retained iPhone diagnostics?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete iPhone Logs", role: .destructive) {
                isExporting = true
                Task {
                    defer { isExporting = false }
                    do {
                        try await collection.deleteRetainedDiagnostics(recorder: recorder)
                        statusMessage = String(localized: "iPhone diagnostics, cached acquisitions and pending handoffs deleted.")
                    } catch { statusMessage = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onDisappear {
            exportTask?.cancel()
            exportTask = nil
            if let exportURL {
                try? FileManager.default.removeItem(at: exportURL)
                self.exportURL = nil
            }
        }
    }

    private var detailedTraceBinding: Binding<Bool> {
        Binding(
            get: { recorder.detailedTraceEnabled },
            set: { enabled in
                if enabled {
                    if bleManager.supportsDetailedRideDiagnostics {
                        recorder.beginDetailedTrace()
                    }
                } else {
                    recorder.endDetailedTrace()
                }
            }
        )
    }

    /// Firmware never acknowledges a marker, so a successful BLE write is the
    /// strongest delivery this screen can report.
    private var deviceMarkerDeliveryStatus: String? {
        guard let deviceMarkerIncidentID,
              let delivery = bleManager.diagnosticsIssueMarkerDelivery,
              delivery.incidentID == deviceMarkerIncidentID else {
            return deviceMarkerStatus
        }
        switch delivery.state {
        case .pending: return String(localized: "Pending")
        case .sent: return String(localized: "Sent to Bicino")
        case .notDelivered: return String(localized: "Not delivered")
        }
    }

    @ViewBuilder
    private func firmwareEvidenceRows(_ manifest: DiagnosticsAcquisitionManifest) -> some View {
        LabeledContent("Firmware storage") {
            switch manifest.firmwareStorage {
            case .sdCard: Text("SD card")
            case .internalFlash: Text("Internal flash (FFat)")
            case nil: Text("Unknown")
            }
        }
        if !manifest.deliveryComplete {
            LabeledContent("Firmware log dates", value: String(localized: "Download incomplete"))
        } else if manifest.expected.isEmpty {
            LabeledContent("Firmware log dates", value: String(localized: "No retained firmware logs"))
        } else if let dates = manifest.firmwareLogDates {
            if let oldest = dates.oldest, let newest = dates.newest {
                LabeledContent("Oldest dated firmware event",
                    value: oldest.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Newest dated firmware event",
                    value: newest.formatted(date: .abbreviated, time: .shortened))
                Text(dates.hasUndatedEvents
                    ? "Dates come from the device clock. Some firmware events have no date."
                    : "Dates come from the device clock.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                LabeledContent("Firmware log dates", value: String(localized: "No dated firmware events"))
            }
        } else {
            LabeledContent("Firmware log dates", value: String(localized: "Unavailable for this collection"))
        }
    }

    private var deviceDiagnosticsSupportLabel: String {
        guard bleManager.isConnected, bleManager.isNavigationReady else {
            return String(localized: "Not connected")
        }
        return bleManager.supportsRideDiagnostics
            ? String(localized: "Diagnostics supported")
            : String(localized: "Firmware unsupported")
    }

    private func formatRemaining(seconds: Int) -> String {
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let remainingSeconds = seconds % 60
        return hours > 0
            ? String(localized: "\(hours)h \(minutes)m \(remainingSeconds)s")
            : String(localized: "\(minutes)m \(remainingSeconds)s")
    }

    private func exportSupportBundle(recorderHistoryOnly: Bool = false) {
        guard !isExporting else { return }
        isExporting = true
        statusMessage = String(localized: "Preparing the support bundle…")
        exportTask = Task { @MainActor in
            defer { isExporting = false }
            do {
                let completedURL: URL
                if recorderHistoryOnly { completedURL = try await recorder.exportBundleAsync() }
                else { completedURL = try await collection.exportForCodex(recorder: recorder) }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: completedURL)
                    return
                }
                if let exportURL {
                    try? FileManager.default.removeItem(at: exportURL)
                }
                exportURL = completedURL
                statusMessage = String(localized: "Support bundle ready to share.")
            } catch {
                if !Task.isCancelled {
                    statusMessage = error.localizedDescription
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        RideDiagnosticsSettingsView(recorder: RideDiagnosticsRecorder())
    }
    .environmentObject(BLEManager())
}
