import SwiftUI

enum SettingsDestination: String, CaseIterable, Identifiable {
    case screens, maps = "saved-maps", routes, rides, settings

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .screens: "Screens"
        case .maps: "Maps"
        case .routes: "Routes"
        case .rides: "Rides"
        case .settings: "Settings"
        }
    }

    var label: LocalizedStringKey {
        switch self {
        case .screens: "Bicino Screens"
        case .maps: "Saved Maps"
        case .routes: "Saved Routes"
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .screens: "rectangle.grid.2x2"
        case .maps: "map"
        case .routes: "point.topleft.down.curvedto.point.bottomright.up"
        case .rides: "figure.outdoor.cycle"
        case .settings: "gearshape"
        }
    }
}

struct SettingsJumpBar: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let jump: (SettingsDestination) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(SettingsDestination.allCases) { destination in
                Button { jump(destination) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: destination.symbol)
                            .font(.system(size: 19, weight: .medium))
                            .frame(height: 22)
                        if !typeSize.isAccessibilitySize {
                            Text(destination.title)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(destination.label)
                .accessibilityIdentifier("settings.jump." + destination.id)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .mapOverlayGlassSurface(cornerRadius: 28)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: 560)
    }
}
