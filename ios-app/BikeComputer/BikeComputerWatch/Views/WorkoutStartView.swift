import SwiftUI

struct WorkoutStartView: View {
    @ObservedObject var manager: WatchWorkoutManager
    @ObservedObject var routeLibrary: WatchRouteLibrary
    @ObservedObject var navigationManager: WatchNavigationManager
    @ObservedObject var navigationSettings: WatchNavigationSettingsStore
    @ObservedObject var favoriteStore: WatchFavoriteStore
    @State private var showingRecoveryResetConfirmation = false

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "figure.outdoor.cycle")
                    .font(.title)
                    .accessibilityHidden(true)

                setupContent

                if manager.locationAuthorizationState == .denied {
                    Label("Route, altitude, and GPS speed unavailable", systemImage: "location.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if manager.state == .failed {
                    Text(failureMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    Button("Dismiss") {
                        manager.dismissSummary()
                    }
                    .buttonStyle(.borderless)
                }

                NavigationLink {
                    WatchRouteLibraryView(
                        routeLibrary: routeLibrary,
                        navigationManager: navigationManager
                    )
                } label: {
                    Label("Offline Navigation", systemImage: "map")
                        .frame(maxWidth: .infinity, minHeight: 52)
                }
                .buttonStyle(.borderless)

                NavigationLink {
                    WatchSettingsView(
                        manager: manager,
                        navigationSettings: navigationSettings,
                        favoriteStore: favoriteStore,
                        navigationManager: navigationManager
                    )
                } label: {
                    Image(systemName: "gearshape")
                        .accessibilityLabel("Settings")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 8)
        }
        .alert(
            "Reset Workout Recovery?",
            isPresented: $showingRecoveryResetConfirmation
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Reset Recovery", role: .destructive) {
                manager.confirmResetCorruptRecovery()
            }
        } message: {
            Text(
                "This may abandon an unfinished ride. Bicino will preserve the damaged recovery file for diagnosis before resetting setup."
            )
        }
    }

    @ViewBuilder
    private var setupContent: some View {
        switch manager.setupState {
        case .checking:
            ProgressView("Checking Health access…")
                .font(.caption)
        case .needsAuthorization:
            Text("Allow Health access to save your workouts.")
                .font(.caption)
                .multilineTextAlignment(.center)
            Button("Set Up Health") {
                manager.requestAuthorization()
            }
            .tint(.blue)
        case .authorizing:
            ProgressView("Finish setup…")
                .font(.caption)
        case .ready:
            VStack(spacing: 6) {
                Button {
                    manager.startOutdoorCycling()
                } label: {
                    Label("Start Ride", systemImage: "play.fill")
                        .frame(maxWidth: .infinity, minHeight: 52)
                }
                .tint(.green)
                .disabled(manager.state == .failed)

                if !manager.canWriteWorkoutRoute {
                    Label("Route won’t be saved", systemImage: "map.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        case .denied:
            VStack(spacing: 6) {
                Text("Allow Workouts in Health to start a ride.")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Text(
                    "Watch Settings › Health › Apps › Bicino"
                )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button("Check Again") {
                manager.refreshAuthorizationIfNeeded()
            }
            .tint(.blue)
        case .unavailable:
            Text("Health data isn’t available on this Watch.")
                .font(.caption)
                .multilineTextAlignment(.center)
        case .failed:
            if manager.hasCorruptRecoveryState {
                Text("Bicino found damaged workout recovery data. Setup is blocked to protect a possible unfinished ride.")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Button("Recover Setup") {
                    showingRecoveryResetConfirmation = true
                }
                .tint(.orange)
            } else if manager.hasUnavailableRecoveryState {
                Text("Workout recovery data couldn’t be read. Unlock the Watch and try again.")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Button("Try Again") {
                    manager.retrySetup()
                }
            } else {
                Text("Health setup couldn’t be completed. Try again when the Watch is unlocked.")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Button("Try Again") {
                    manager.retrySetup()
                }
            }
        }
    }

    private var failureMessage: String {
        switch manager.snapshot.errorCode {
        case .authorizationDenied:
            String(localized: "Health access was denied. No workout was saved.")
        case .anotherWorkoutActive:
            String(localized: "Another app took over the Watch workout session. Check the Watch before starting again.")
        case .setupRequired:
            String(localized: "Finish workout setup before starting.")
        case .watchUnavailable:
            String(localized: "This Watch is unavailable for workouts.")
        case .finalSummaryUnavailable:
            String(localized: "The final workout summary was not available. Check Health before starting again.")
        case .terminalChoiceConflict:
            String(localized: "The other finish choice was already committed.")
        case .terminalChoiceUnconfirmed:
            String(localized: "The requested finish choice could not be confirmed.")
        case .segmentMarkFailed:
            String(localized: "A segment could not be marked. The workout itself is unchanged.")
        case .segmentMarkUnconfirmed:
            String(localized: "A segment is still being confirmed. Check the live workout.")
        case .segmentFinalizationPending:
            String(localized: "Open the live workout to finish saving a pending segment.")
        case .sessionFailed, .unknown, nil:
            String(localized: "The workout couldn’t be started or recovered.")
        }
    }
}
