import SwiftUI

/// Settings for sending finished rides to Strava.
struct StravaRideUploadSettingsView: View {
    @ObservedObject var uploads: StravaRideUploadCoordinator
    @ObservedObject var strava: StravaIntegrationCoordinator
    @Environment(\.openURL) private var openURL

    private static let distanceChoices: [Double] = [0, 500, 1_000, 2_000, 5_000]
    private static let durationChoices: [TimeInterval] = [0, 120, 300, 600, 900]

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Upload Rides to Strava",
                    isOn: Binding(
                        get: { uploads.settings.automatic },
                        set: { uploads.setAutomatic($0) }
                    )
                )
                .disabled(uploads.isTurningOn || strava.activity.isBusy)
                if strava.activity == .authorizing {
                    // The sign-in may have been left in Strava or the browser.
                    HStack {
                        ProgressView()
                        Text("Waiting for Strava")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { strava.cancelUserOperation() }
                            .buttonStyle(.borderless)
                    }
                }
            } footer: {
                // One literal, so the catalog holds the whole paragraph.
                Text("Finished rides recorded with Bicino on iPhone or Apple Watch are sent to your Strava account: route, time, distance, elevation and heart rate. Bicino reads them from Apple Health and sends them straight to Strava. Only rides that end after you turn this on are sent automatically.")
            }

            if let notice = uploads.notice {
                Section {
                    noticeRow(notice)
                }
            }

            Section {
                Picker(
                    "Minimum Distance",
                    selection: Binding(
                        get: { uploads.settings.minimumDistanceMeters },
                        set: {
                            uploads.setMinimums(
                                distanceMeters: $0,
                                durationSeconds: uploads.settings.minimumDurationSeconds
                            )
                        }
                    )
                ) {
                    ForEach(Self.distanceChoices, id: \.self) { meters in
                        Text(Self.distanceLabel(meters)).tag(meters)
                    }
                }
                Picker(
                    "Minimum Time",
                    selection: Binding(
                        get: { uploads.settings.minimumDurationSeconds },
                        set: {
                            uploads.setMinimums(
                                distanceMeters: uploads.settings.minimumDistanceMeters,
                                durationSeconds: $0
                            )
                        }
                    )
                ) {
                    ForEach(Self.durationChoices, id: \.self) { seconds in
                        Text(Self.durationLabel(seconds)).tag(seconds)
                    }
                }
            } footer: {
                Text("Shorter rides are not sent automatically. You can still send one below.")
            }

            Section {
                if uploads.rides.isEmpty {
                    Text("No Bicino rides in Apple Health from the last 30 days.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(uploads.rides) { ride in
                        rideRow(ride)
                    }
                }
            } header: {
                Text("Recent Rides")
            } footer: {
                Text("Rides with a Bicino connected are labelled Bicino One on Strava. Disconnecting Strava stops uploads. Activities already on Strava stay there.")
            }
        }
        .navigationTitle("Strava")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            strava.activate()
            uploads.activate()
            uploads.refreshRides()
        }
    }

    @ViewBuilder
    private func noticeRow(_ notice: StravaRideUploadCoordinator.Notice) -> some View {
        switch notice {
        case .allowUploads:
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    "Strava has not allowed Bicino to upload rides.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
                Button("Connect Strava and Allow Uploads") {
                    uploads.connectForUploads()
                }
                .disabled(strava.activity.isBusy)
            }
        case .phoneLocked:
            Label(
                "Apple Health is locked. Rides are sent after you unlock your iPhone.",
                systemImage: "lock.fill"
            )
        case .healthUnavailable:
            Label(
                "Bicino could not read your rides from Apple Health. Check Health access for Bicino in Settings.",
                systemImage: "heart.slash"
            )
        case .storage:
            Label(
                "Bicino could not save the upload record on this iPhone.",
                systemImage: "externaldrive.badge.exclamationmark"
            )
        }
    }

    private func rideRow(_ ride: StravaRideUploadCoordinator.Ride) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(ride.candidate.startDate.formatted(date: .abbreviated, time: .shortened))
                Text(Self.summary(ride))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let detail = ride.record?.detail {
                    Text(Self.localized(detail))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            rideAction(ride)
        }
    }

    @ViewBuilder
    private func rideAction(_ ride: StravaRideUploadCoordinator.Ride) -> some View {
        switch ride.record?.state {
        case .done:
            if let activityID = ride.record?.activityID,
               let url = URL(string: "https://www.strava.com/activities/\(activityID)") {
                Button("Open") { openURL(url) }
                    .buttonStyle(.borderless)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .sending, .accepted:
            ProgressView()
        case .pending, .waitingForRoute:
            // Already on its way out; it goes when its wait is over.
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        case .checkStrava, .failed:
            Button("Send Again") { uploads.upload(ride) }
                .buttonStyle(.borderless)
                .disabled(uploads.isWorking)
        case .skipped, nil:
            Button("Upload") { uploads.upload(ride) }
                .buttonStyle(.borderless)
                .disabled(uploads.isWorking)
        }
    }

    static func summary(_ ride: StravaRideUploadCoordinator.Ride) -> String {
        var parts: [String] = []
        if let meters = ride.candidate.distanceMeters {
            parts.append(Measurement(value: meters, unit: UnitLength.meters).formatted(
                .measurement(width: .abbreviated, usage: .road)
            ))
        }
        parts.append(stateLabel(ride.record?.state))
        return parts.joined(separator: " · ")
    }

    static func stateLabel(_ state: StravaRideUploadState?) -> String {
        switch state {
        case nil: String(localized: "Not sent")
        case .pending: String(localized: "Waiting to send")
        case .waitingForRoute: String(localized: "Waiting for the route from Apple Watch")
        case .sending: String(localized: "Sending")
        case .accepted: String(localized: "Strava is processing")
        case .done: String(localized: "On Strava")
        case .checkStrava: String(localized: "No answer from Strava")
        case .failed: String(localized: "Not accepted")
        case .skipped: String(localized: "Skipped")
        }
    }

    /// The upload record keeps its reasons in English. The screen shows a
    /// reason in the rider's language when the catalog knows the sentence;
    /// Strava's own words stay as Strava wrote them.
    static func localized(_ detail: String) -> String {
        String(localized: String.LocalizationValue(detail))
    }

    static func distanceLabel(_ meters: Double) -> String {
        meters == 0 ? String(localized: "None") : Measurement(value: meters, unit: UnitLength.meters).formatted(
            .measurement(width: .abbreviated, usage: .road)
        )
    }

    static func durationLabel(_ seconds: TimeInterval) -> String {
        seconds == 0 ? String(localized: "None") : Duration.seconds(seconds).formatted(
            .units(allowed: [.minutes], width: .abbreviated)
        )
    }
}
