//
//  OfflineMapOnboardingView.swift
//  BikeComputer
//
//  First-run welcome and guided current-location map install flow.
//

import CoreLocation
import SwiftUI
import UIKit

struct InstalledMapSwitchPrompt: View {
    let mapName: String
    let onCancel: () -> Void
    let onOpenSavedMaps: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "map.circle")
                .font(.system(size: 42, weight: .semibold))
                .foregroundColor(.accentColor)
                .accessibilityHidden(true)
            Text("Switch Bicino map?")
                .font(.title2.weight(.semibold))
            Text("Your current map does not cover this location. \(mapName) is already saved to your Bicino. Open Saved Maps to switch to it.")
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Saved Maps", action: onOpenSavedMaps)
                .buttonStyle(.borderedProminent)
            Button("Cancel", action: onCancel)
                .buttonStyle(.bordered)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 24, x: 0, y: 12)
        .padding(.horizontal, 22)
        .accessibilityIdentifier("installed-map-switch-prompt")
    }
}

struct OfflineMapOnboardingView: View {
    @ObservedObject var manager: OfflineMapManager
    let step: OfflineMapOnboardingStep
    let location: CLLocation?
    let locationAuthorizationStatus: CLAuthorizationStatus
    let onAddBicino: () -> Void
    let onUseIPhone: () -> Void
    let onRequestLocation: () -> Void
    let onChooseArea: () -> Void
    let onClose: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if allowsClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }

                Spacer()
            }

            VStack(spacing: 18) {
                artwork

                Text(step.title)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)

                Text(step.message(for: locationAuthorizationAction))
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                actionContent
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 24, x: 0, y: 12)
        .padding(.horizontal, 22)
    }

    @ViewBuilder
    private var artwork: some View {
        switch step {
        case .welcome:
            VStack(spacing: 14) {
                Image("BicinoOneSettingsPromo")
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .frame(height: 170)
                    .clipped()
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: 14,
                            style: .continuous
                        )
                    )
                    .accessibilityHidden(true)

                Image("BicinoLogo")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(Color.bicinoBrandRed)
                    .frame(width: 88, height: 64)
                    .accessibilityLabel("Bicino")
            }

        case .location:
            Image(systemName: "location.circle")
                .font(.system(size: 42, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(height: 48)

        case .download:
            Image(systemName: "map.circle")
                .font(.system(size: 42, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(height: 48)
        }
    }

    @ViewBuilder
    private var actionContent: some View {
        switch step {
        case .welcome:
            VStack(spacing: 12) {
                Button(action: onAddBicino) {
                    Label("Connect your Bicino", systemImage: "bicycle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button(action: onUseIPhone) {
                    Text("Skip")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

        case .location:
            locationActions

        case .download:
            VStack(spacing: 12) {
                if manager.isBusy {
                    ProgressView(value: manager.transferProgress > 0 ? manager.transferProgress : nil)
                    Text(manager.statusMessage.isEmpty ? String(localized: "Preparing map") : manager.statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                } else if locationAuthorizationAction != .none {
                    locationActions
                } else if location == nil {
                    ProgressView()
                    Text("Finding your location…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Button(action: onChooseArea) {
                        Label("Choose Area", systemImage: "rectangle.dashed")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }

                if let error = manager.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                }
            }
        }
    }

    private var locationActions: some View {
        Group {
            switch locationAuthorizationAction {
            case .requestInApp:
                Button(action: onRequestLocation) {
                    Text("Continue")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

            case .openSettings:
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    Text("Open iPhone Settings")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

            case .none:
                EmptyView()
            }
        }
    }

    private var locationAuthorizationAction: LocationAuthorizationRemediation {
        LocationAuthorizationRemediationPolicy.action(
            for: locationAuthorizationStatus
        )
    }

    private var allowsClose: Bool {
        switch step {
        case .welcome:
            return false
        case .location, .download:
            return LocationAuthorizationRemediationPolicy.allowsDismissal(
                for: locationAuthorizationStatus
            )
        }
    }
}

private extension OfflineMapOnboardingStep {
    var title: String {
        switch self {
        case .welcome:
            return String(localized: "Welcome to Bicino")
        case .location:
            return String(localized: "Allow Location Access")
        case .download:
            return String(localized: "Download Map")
        }
    }

    func message(
        for locationAuthorizationAction: LocationAuthorizationRemediation
    ) -> String {
        switch self {
        case .welcome:
            return String(localized: "Set up your Bicino One, or continue with your iPhone as a cycling computer.")
        case .location:
            switch locationAuthorizationAction {
            case .requestInApp:
                return String(localized: "Bicino uses your location for maps, navigation, and ride tracking.")
            case .openSettings:
                return String(localized: "Location access is needed for maps, navigation, and ride tracking. You can grant access in iPhone Settings.")
            case .none:
                return String(localized: "Location access is ready for maps, navigation, and ride tracking.")
            }
        case .download:
            switch locationAuthorizationAction {
            case .requestInApp:
                return String(localized: "Your current location is used to prepare the right offline map for your Bicino.")
            case .openSettings:
                return String(localized: "Location access is needed to prepare a map for your current area. You can grant access in iPhone Settings.")
            case .none:
                return String(localized: "Choose an area to download to your Bicino.")
            }
        }
    }
}

private extension Color {
    static let bicinoBrandRed = Color(
        red: 1,
        green: 55.0 / 255.0,
        blue: 46.0 / 255.0
    )
}
