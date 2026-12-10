import SwiftUI

enum SettingsCollectionLayout: String {
    static let preferenceKey = "settings.collectionLayout.v1"

    case list
    case grid
}

struct SettingsCollectionLayoutPicker: View {
    @Binding var layout: SettingsCollectionLayout

    var body: some View {
        Picker("Settings layout", selection: $layout) {
            Image(systemName: "list.bullet")
                .accessibilityLabel("List View")
                .tag(SettingsCollectionLayout.list)
            Image(systemName: "square.grid.2x2")
                .accessibilityLabel("Grid View")
                .tag(SettingsCollectionLayout.grid)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 86)
        .accessibilityIdentifier("settings.collectionLayout")
    }
}

struct SettingsCollectionGrid<Item: Identifiable, Content: View>: View {
    private struct Row: Identifiable {
        let id: Item.ID
        let items: ArraySlice<Item>
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let items: [Item]
    @ViewBuilder let tile: (Item) -> Content

    init(_ items: [Item], @ViewBuilder tile: @escaping (Item) -> Content) {
        self.items = items
        self.tile = tile
    }

    var body: some View {
        let columns = dynamicTypeSize.isAccessibilitySize ? 1 : (horizontalSizeClass == .regular ? 3 : 2)
        let rows = stride(from: 0, to: items.count, by: columns).map { start in
            Row(id: items[start].id, items: items[start..<min(start + columns, items.count)])
        }

        // Each grid row is a Form row so offscreen tiles stay lazy.
        ForEach(rows) { row in
            HStack(alignment: .top, spacing: 12) {
                ForEach(row.items) { item in
                    tile(item)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                ForEach(row.items.count..<columns, id: \.self) { _ in
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowSeparator(.hidden)
        }
    }
}

struct SettingsCollectionTile<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct SettingsDeviceScreenArtwork: View {
    let type: ConfiguredDeviceScreenType

    var body: some View {
        Rectangle()
            .fill(.black)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let asset {
                    if type == .batteryStatus {
                        // Keep the bezel from the Ride Stats template and
                        // replace only its display with the battery photo.
                        Image("BicinoScreenRideStats")
                            .resizable()
                            .scaledToFit()
                        Image(asset)
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(1.42)
                            .mask { Circle().scaleEffect(0.88) }
                    } else {
                        Image(asset)
                            .resizable()
                            .scaledToFit()
                    }
                }
            }
            .clipShape(Circle())
            .accessibilityHidden(true)
    }

    // Still images from the Ride screens and Gallery sections of bicino.com.
    private var asset: String? {
        switch type {
        case .map: "BicinoScreenMap"
        case .navigation: "BicinoScreenNavigation"
        case .rideStats: "BicinoScreenRideStats"
        case .mapPlusNavigation: "BicinoScreenMapNavigation"
        case .batteryStatus: "BicinoScreenBattery"
        case .elevation: "BicinoScreenElevation"
        case .nearby: "BicinoScreenNearby"
        case .speed: "BicinoScreenSpeed"
        case .powerCadence: "BicinoScreenPowerCadence"
        case .clock: "BicinoScreenClock"
        case .music: "BicinoScreenMusic"
        case .worldRadio: nil
        }
    }
}
