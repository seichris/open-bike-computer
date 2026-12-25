import SwiftUI

struct StravaRidesSection: View {
    @EnvironmentObject private var uploads: StravaRideUploadService
    @EnvironmentObject private var strava: StravaIntegrationCoordinator
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var rideMaps: RideMapStore
    @State private var count = 10
    let showMap: (StravaRideUploadCandidate) -> Void
    let showOptions: () -> Void
    let showConnection: () -> Void
    @State private var decision: Decision?
    @State private var requestingAccess = false
    @State private var healthNotice = false
    @State private var problem: Problem?

    /// Why a tap on a ride queued nothing.
    private enum Problem { case paused, notStored }

    struct Decision: Identifiable {
        let id = UUID()
        let title: LocalizedStringKey
        let question: StravaRideSendQuestion
        let action: () -> Void
    }

    /// The sender's own word, so a button is never open while it would refuse.
    private var paused: Bool { uploads.connection.isPaused }

    var body: some View {
        Section {
            if StravaOAuthPurposeV1.uploadsEnabled {
                status
            } else if uploads.healthError {
                Text("Unlock your iPhone and check Health access.")
            }
            ForEach(uploads.candidates.prefix(count), id: \.workoutID) { ride in
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    HStack(alignment: .top, spacing: 12) {
                        RideMapThumbnail(ride: ride) { showMap(ride) }
                        rideRow(ride, at: context.date)
                    }
                }
            }
            if uploads.candidates.count > count {
                Button("Show More") { count += 10 }
            }
            if uploads.candidates.isEmpty { Text("No rides yet").foregroundStyle(.secondary) }
            Button("Check Health access") { askHealth(explain: true) }
                .disabled(requestingAccess)
        } header: {
            HStack {
                Text("Rides")
                Spacer()
                if StravaOAuthPurposeV1.uploadsEnabled {
                    Button { showOptions() } label: {
                        Image(systemName: "gearshape").font(.body).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Strava upload settings")
                    .accessibilityIdentifier("stravaUploadSettings")
                }
            }
        } footer: {
            if StravaOAuthPurposeV1.uploadsEnabled {
                VStack(alignment: .leading, spacing: 5) {
                    if uploads.settings.automatic {
                        Text("Automatic Strava upload is on · \(uploads.settings.minimumsText)")
                    } else {
                        Text("Automatic Strava upload is off.")
                    }
                    StravaUploadDisclosure()
                }
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            await uploads.refreshRides()
            rideMaps.retryMissing()
            uploads.onRequest(true)
        }
        // After any Health question, also from the upload settings or a ride
        // map: rides from the Watch may be in reach only now.
        .onChange(of: rideMaps.accessRevision) { _ in
            Task { await uploads.refreshRides() }
        }
        .alert(item: $decision) { item in
            Alert(title: Text(item.title), message: Text(verbatim: item.question.message),
                  primaryButton: .default(Text("Send"), action: item.action),
                  secondaryButton: .cancel())
        }
        .alert("Not sent", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        ), presenting: problem) { _ in
            Button("OK") {}
        } message: { problem in
            Text(problem == .paused ? "Strava uploads are temporarily paused." :
                "Upload record unavailable. Unlock your iPhone and check storage.")
        }
        .alert("Health access", isPresented: $healthNotice) {
            Button("OK") {}
        } message: {
            if StravaOAuthPurposeV1.uploadsEnabled {
                Text("In Health, open your profile → Apps → Bicino and allow workouts, workout routes, heart rate, cycling distance and active energy. Only rides recorded by this app or its Watch app appear here.")
            } else {
                Text("Allow Bicino to read workouts and workout routes in Health to see this map.")
            }
        }
    }

    @ViewBuilder private var status: some View {
        if uploads.isLocked || uploads.lastBlocker == .storage {
            Text("Upload record unavailable. Unlock your iPhone and check storage.")
        } else if uploads.healthError || uploads.lastBlocker == .phoneLocked {
            Text("Unlock your iPhone and check Health access.")
        } else if paused {
            Text("Strava uploads are temporarily paused.")
        } else if uploads.lastBlocker == .waiting {
            Text("Waiting for a connection. Bicino will retry.")
        }
        if (uploads.refreshUnavailable || uploads.deliveryUnavailable) && uploads.hasWork {
            Text("Background refresh is unavailable. Open Bicino to retry waiting rides.")
        }
        if strava.disconnectPending {
            Button("Retry cleanup") { strava.disconnectAndDeleteData(confirmedTarget: nil) }
        } else if !uploads.connection.mayUpload {
            Button { showConnection() } label: {
                Label {
                    Text(uploads.connection.connected ? "Reconnect Strava" : "Connect Strava")
                } icon: { StravaMark() }
            }
        }
        if uploads.settings.turnedOffByItself {
            Text("Upload is off. Turn it on to send new rides to Strava.")
        }
        if let ending = uploads.ending {
            Text(ending.deletedAt == nil ? "The previous Strava connection ended." : "The previous Strava connection ended and its server data was deleted.")
            Button("Dismiss") { uploads.dismissEnding() }
        }
        if uploads.heldRideCount > 0, let authorization = uploads.connection.authorizationID {
            VStack(alignment: .leading, spacing: 8) {
                Text("Send \(uploads.heldRideCount) waiting rides to the Strava account connected now?")
                Text("A ride that another iPhone already sent can appear on Strava twice.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Send") {
                        if uploads.connection.authorizationID == authorization {
                            uploads.answerHeldRides(send: true)
                        }
                    }.disabled(!uploads.connection.mayUpload || paused)
                    Button("Don’t send") {
                        if uploads.connection.authorizationID == authorization {
                            uploads.answerHeldRides(send: false)
                        }
                    }
                }.buttonStyle(.bordered)
            }
        }
    }

    private func rideRow(_ ride: StravaRideUploadCandidate, at date: Date) -> some View {
        let record = uploads.state.ledger[ride.workoutID]
        let row = record?.row(at: date)
        let actions = row?.actions ?? [.upload]
        return VStack(alignment: .leading, spacing: 5) {
            Text(ride.startDate, format: .dateTime.weekday().month().day().year().hour().minute())
                .font(.subheadline.weight(.semibold))
            HStack {
                if let meters = ride.distanceMeters {
                    Text(Measurement(value: meters, unit: UnitLength.meters), format: .measurement(width: .abbreviated, usage: .road))
                }
                Text(Duration.seconds(ride.activeDuration), format: .time(pattern: .hourMinuteSecond))
            }.font(.subheadline.monospacedDigit())
            if StravaOAuthPurposeV1.uploadsEnabled {
                Text(row?.note ?? "Not uploaded").font(.footnote).foregroundStyle(.secondary)
                if record?.sentWithoutHeartRate == true {
                    Text("Sent without heart rate").font(.caption)
                }
                if let activity = row?.activityID, record?.authorizationID == uploads.connection.authorizationID,
                   let url = URL(string: "https://www.strava.com/activities/" + activity) {
                    Link("View on Strava", destination: url)
                } else if row?.state == .couldNotConfirm {
                    Link("Open Strava", destination: URL(string: "https://www.strava.com/athlete/training")!)
                }
                ForEach(actions, id: \.self) { action in
                    if action != .chooseAccount {
                        Button { handle(action, ride: ride) } label: {
                            HStack(spacing: 5) {
                                if action == .upload { StravaMark() }
                                Text(action.label)
                            }
                        }
                        .disabled(paused || strava.disconnectPending || requestingAccess || uploads.isLocked)
                    }
                }
            }
        }.buttonStyle(.borderless).padding(.vertical, 3)
    }

    private func askHealth(explain: Bool = false) {
        requestingAccess = true
        Task {
            defer { requestingAccess = false }
            do {
                try await uploads.requestHealthAccess()
                uploads.onRequest(true)
                healthNotice = explain
            } catch { healthNotice = true }
        }
    }

    private func handle(_ action: StravaRideUploadAction, ride: StravaRideUploadCandidate) {
        switch action {
        case .allowRouteAccess, .checkHealthAccess: askHealth(explain: action == .checkHealthAccess); return
        case .reconnect: showConnection(); return
        default: break
        }
        guard uploads.connection.mayUpload, let authorization = uploads.connection.authorizationID else {
            showConnection()
            return
        }
        guard let question = StravaRideSendQuestion(
            action, record: uploads.state.ledger[ride.workoutID], authorizationID: authorization
        ) else { return }
        decision = Decision(
            title: question.accountChanged ? "Send to the current Strava account?" : action.label,
            question: question
        ) {
            requestingAccess = true
            Task {
                defer { requestingAccess = false }
                do { try await uploads.requestHealthAccess() } catch { healthNotice = true; return }
                switch uploads.requestSend(ride, confirmed: question) {
                case .queued, .nothingToDo: break // the row shows it
                case .needsAccountChoice: handle(action, ride: ride)
                case .needsSignIn: showConnection()
                case .uploadPaused: problem = .paused
                case .notStored: problem = .notStored
                }
            }
        }
    }
}

private struct StravaMark: View {
    var body: some View {
        Image("StravaImportLogo").resizable().scaledToFit().frame(width: 19, height: 19).accessibilityHidden(true)
    }
}

private struct StravaUploadDisclosure: View {
    var body: some View {
        Text("Strava receives your route, elevation, time, distance, heart rate, calories and device name when available. Bicino uses the workout ID and start and end times to prevent duplicate uploads.")
    }
}

struct StravaPermissionDisclosure: View {
    var body: some View {
        Group {
            if StravaOAuthPurposeV1.uploadsEnabled {
                Text("Bicino asks to read your routes, upload rides you choose and read activities to confirm uploads. You can uncheck permissions on Strava. Bicino never edits or deletes Strava activities. Connecting alone does not turn on automatic uploads.")
            } else {
                Text("Bicino asks to read your Strava routes, including private routes you choose to share.")
            }
        }
        .font(.footnote).foregroundStyle(.secondary)
    }
}

struct StravaAccountSheet: View {
    @EnvironmentObject private var strava: StravaIntegrationCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var target: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if strava.isConnected {
                        LabeledContent("Private routes", value: strava.connectionStatus.canReadPrivateRoutes ? String(localized: "Allowed") : String(localized: "Not allowed"))
                        if StravaOAuthPurposeV1.uploadsEnabled {
                            LabeledContent("Ride upload", value: strava.canUploadRides ? String(localized: "Allowed") : String(localized: "Not allowed"))
                        }
                        Link("Open Strava", destination: URL(string: "https://www.strava.com/athlete")!)
                    }
                    StravaPermissionDisclosure()
                    Button { strava.connect() } label: {
                        HStack {
                            StravaMark()
                            Text(strava.isConnected ? "Reconnect Strava" : "Connect with Strava")
                        }
                    }.disabled(strava.activity.isBusy || strava.disconnectPending || !strava.isConfigured)
                    if strava.activity.isBusy { ProgressView() }
                    if let message = strava.errorMessage { Text(message).foregroundStyle(.red) }
                }
                if strava.canDisconnect {
                    Section {
                        Button(role: .destructive) {
                            target = strava.disconnectTarget
                            confirming = true
                        } label: {
                            Text(strava.disconnectPending ? "Retry cleanup" : "Disconnect Strava and Delete Data")
                        }.disabled(strava.activity.isBusy)
                    }
                }
                if let receipt = strava.disconnectReceipt {
                    Text(receipt.serverDeleted == true ? "Strava data deleted from Bicino’s server." : "Disconnected on this iPhone. Other connected phones may retain access.")
                }
            }
            .navigationTitle("Strava")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") {
                    if strava.activity == .authorizing { strava.cancelUserOperation() }
                    dismiss()
                }
            }
            .interactiveDismissDisabled(strava.activity.isBusy)
            // The status may date from a start without a network.
            .task { strava.refreshAndRevalidate() }
            .alert("Disconnect Strava and Delete Data?", isPresented: $confirming) {
                Button("Cancel", role: .cancel) {}
                Button("Disconnect", role: .destructive) {
                    strava.disconnectAndDeleteData(confirmedTarget: target)
                }
            } message: {
                if StravaOAuthPurposeV1.uploadsEnabled {
                    Text("This stops uploads and removes this phone’s upload history, cached Strava routes and reload references. Synced route copies are queued for deletion. Activities on Strava stay unchanged.")
                } else {
                    Text("Bicino will remove its Strava connection, cached routes, and reload references. This does not delete routes on Strava.")
                }
            }
        }
    }
}

/// Only the local rider sees this. The name is never part of a social profile.
struct StravaProfileIdentity: View {
    @EnvironmentObject private var strava: StravaIntegrationCoordinator

    var body: some View {
        if let id = strava.profileAuthorizationID {
            StravaAthleteLabel(authorizationID: id)
                .id(id)
        } else if !StravaOAuthPurposeV1.uploadsEnabled && strava.isConnected && !strava.disconnectPending {
            // Route-only grants may lack the confirmation required to read a name.
            HStack(spacing: 6) {
                StravaMark()
                Text("Strava")
                Text(verbatim: "·").accessibilityHidden(true)
                Text("Connected")
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }
}

private struct StravaAthleteLabel: View {
    @EnvironmentObject private var strava: StravaIntegrationCoordinator
    let authorizationID: String
    @State private var name: String?

    var body: some View {
        HStack(spacing: 6) {
            Image("StravaImportLogo").resizable().scaledToFit()
                .frame(width: 14, height: 14).accessibilityHidden(true)
            if let name { Text(verbatim: name) }
            else { Text("Strava") }
            Text(verbatim: "·").accessibilityHidden(true)
            Text("Connected")
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Strava"))
        .accessibilityValue(name.map { Text(verbatim: $0) + Text(verbatim: ", ") + Text("Connected") } ?? Text("Connected"))
        .task { name = await strava.athleteDisplayName(for: authorizationID) }
    }
}

struct StravaProfileSection: View {
    @EnvironmentObject private var strava: StravaIntegrationCoordinator
    @State private var showAccount = false
    let signedIn: Bool
    var body: some View {
        if signedIn || strava.isConnected || strava.canDisconnect {
            Section {
                Button { showAccount = true } label: {
                    HStack {
                        StravaMark()
                        Text(strava.isConnected ? "Strava" : "Connect Strava")
                        Spacer()
                        if StravaOAuthPurposeV1.uploadsEnabled && strava.isConnected && !strava.canUploadRides {
                            Text("Reconnect to upload").font(.caption).foregroundStyle(.secondary)
                        } else if strava.profileAuthorizationID != nil || (!StravaOAuthPurposeV1.uploadsEnabled && strava.isConnected) {
                            Label("Connected", systemImage: "checkmark.circle.fill")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                if strava.isConnected {
                    Text("Strava stays connected on this iPhone when you sign out of Bicino or delete your Bicino account.")
                }
            }.sheet(isPresented: $showAccount) { StravaAccountSheet() }
        }
    }
}

struct StravaOptionsSheet: View {
    @EnvironmentObject private var uploads: StravaRideUploadService
    @Environment(\.dismiss) private var dismiss
    @State private var connect = false
    @State private var confirming = false
    @State private var enabling = false
    @State private var failed = false
    @State private var target: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Upload Rides to Strava", isOn: Binding(
                        get: { uploads.settings.automatic },
                        set: { on in
                            if !on { uploads.setAutomatic(false) }
                            else if uploads.connection.switchNeedsSignIn { connect = true }
                            else { target = uploads.connection.authorizationID; confirming = true }
                        }
                    ))
                    .disabled(enabling || uploads.isLocked || (!uploads.settings.automatic && uploads.connection.connected && !uploads.connection.uploadAvailable))
                    .accessibilityIdentifier("stravaAutomaticUpload")
                    Button { connect = true } label: {
                        HStack { StravaMark(); Text(uploads.connection.connected ? "Strava" : "Connect Strava") }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Only new Bicino rides are added automatically. Turning this off stops adding new rides. Already queued rides can still finish.")
                        StravaUploadDisclosure()
                    }
                }
                Section {
                    Picker("Minimum Distance", selection: Binding(
                        get: { uploads.settings.minimumDistanceMeters },
                        set: { uploads.setMinimums(distanceMeters: $0, durationSeconds: uploads.settings.minimumDurationSeconds) }
                    )) {
                        Text("None").tag(0.0)
                        ForEach([0.5, 1, 2, 5, 10], id: \.self) { km in
                            Text("\(km.formatted()) km").tag(km * 1000)
                        }
                    }
                    Picker("Minimum Time", selection: Binding(
                        get: { uploads.settings.minimumDurationSeconds },
                        set: { uploads.setMinimums(distanceMeters: uploads.settings.minimumDistanceMeters, durationSeconds: $0) }
                    )) {
                        Text("None").tag(0.0)
                        ForEach([2, 5, 10, 15, 30], id: \.self) { minutes in
                            Text("\(minutes) min").tag(Double(minutes * 60))
                        }
                    }
                } footer: { Text("Minimums apply only to automatic uploads.") }
            }
            .navigationTitle("Strava uploads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(isPresented: $connect) { StravaAccountSheet() }
            .alert("Upload new rides automatically?", isPresented: $confirming) {
                Button("Cancel", role: .cancel) {}
                Button("Turn On") {
                    enabling = true
                    Task {
                        defer { enabling = false }
                        do {
                            try await uploads.requestHealthAccess()
                            guard target == uploads.connection.authorizationID, uploads.setAutomatic(true) else {
                                failed = true
                                return
                            }
                        } catch { failed = true }
                    }
                }
            } message: { StravaUploadDisclosure() }
            .alert("Couldn’t enable upload. Check Health access and your Strava connection.", isPresented: $failed) { Button("OK") {} }
        }
    }
}

private extension StravaRideUploadSettings {
    var minimumsText: String {
        "\((minimumDistanceMeters / 1000).formatted()) km · \(Int(minimumDurationSeconds / 60)) min"
    }
}

private extension StravaRideUploadAction {
    var label: LocalizedStringKey {
        switch self {
        case .upload: "Upload"
        case .sendAgain: "Send again"
        case .sendWithoutMap: "Send without map"
        case .allowRouteAccess: "Allow"
        case .checkHealthAccess: "Check Health access"
        case .reconnect: "Reconnect Strava"
        case .chooseAccount: "Choose account"
        }
    }
}

private extension StravaRideUploadRowState {
    var note: LocalizedStringKey {
        switch reason {
        case .routePermissionNotAsked: return "Allow Bicino to read workout routes"
        case .routeNotArrived: return "Waiting for the route from Apple Watch"
        case .routeUnreadable: return "Can’t read this ride’s route"
        case .heartRateNotArrived: return "Waiting for heart rate from Apple Watch"
        case .heartRateUnreadable: return "Can’t read this ride’s heart rate"
        case .waitingForStrava: return "Waiting for Strava"
        case .sendingFromAnotherPhone: return "Sending from another iPhone"
        case .fileTooLarge: return "Not sent · File too large"
        case .nothingToSend: return "Not sent · No route or heart rate"
        case .workoutNotInHealth: return "Not found in Health"
        case .belowMinimumDistance, .belowMinimumDuration: return "Below automatic upload minimum"
        case .longerThanSevenDays, .rideTimesInvalid: return "Invalid ride duration"
        case .fileNotAccepted, .fileUnreadable: return "Strava could not read this file"
        case .otherActivityAtThisTime: return "Another activity at this time"
        case .waitedLongerThan90Days, .olderThan90Days: return "Older than 90 days"
        case .limitWaitedTooLong, .earlierActivityStillDeleting, .notSentOther, .riderDeclinedAccount, .requestNotAccepted, nil: break
        }
        switch state {
        case .pending: return "Waiting"
        case .waitingForPiece: return "Waiting for Health"
        case .waitingForPermission: return "Reconnect Strava to upload"
        case .heldForRider: return "Waiting for your answer"
        case .sending: return "Sending"
        case .confirming: return "Confirming with Strava"
        case .done: return activityID == nil ? "Uploaded" : "On Strava"
        case .deletedOnStrava: return "Deleted on Strava"
        case .otherActivity: return "Strava already has an activity at this time"
        case .couldNotConfirm: return "Couldn’t confirm"
        case .failed: return "Not sent"
        case .skipped: return "Not uploaded"
        }
    }
}
