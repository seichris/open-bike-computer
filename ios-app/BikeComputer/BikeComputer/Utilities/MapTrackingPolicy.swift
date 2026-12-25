import CoreGraphics
import Foundation

enum MapTrackingBehavior: Equatable {
    case none
    case follow
    case followWithHeading
}

enum MapTrackingPolicy {
    static func desiredMode(
        isNavigating: Bool,
        isSimulationMode: Bool = false,
        isOfflineMapSelectionActive: Bool,
        isDestinationSelectionActive: Bool
    ) -> MapTrackingBehavior {
        // Test navigation drives the camera from the simulated position and
        // course; MapKit tracking would keep re-centring on the phone's real
        // location and compass and fight it.
        guard !isSimulationMode, !isOfflineMapSelectionActive,
              !isDestinationSelectionActive else { return .none }
        return isNavigating ? .followWithHeading : .follow
    }

    static func shouldApplyDesiredMode(
        currentMode: MapTrackingBehavior,
        desiredMode: MapTrackingBehavior,
        preservesCurrentTracking: Bool
    ) -> Bool {
        guard currentMode != desiredMode else { return false }

        // GPS and view updates must preserve both a pan (.none) and a mode
        // selected with the native tracking button. Selection overlays still
        // need to stop tracking so their camera remains under user control.
        if preservesCurrentTracking, desiredMode != .none {
            return false
        }

        return true
    }
}

enum MainMapSearchLayoutPolicy {
    static func showsSupplementaryMapChrome(
        isSearchPanelExpanded: Bool
    ) -> Bool {
        !isSearchPanelExpanded
    }
}

/// The firmware update dot on the map's Settings button. The control rail
/// clips its content to a rounded shape, and the rider's photo reaches further
/// into the rail's corner than the gear does.
enum MapControlBadgeLayout {
    static let cellSize = CGSize(width: 52, height: 50)
    static let railCornerRadius: CGFloat = 26
    static let photoDiameter: CGFloat = 32
    static let dotDiameter: CGFloat = 8
    /// Keeps the dot apart from the photo under it.
    static let photoRingWidth: CGFloat = 1.5

    /// From the icon's top trailing corner.
    static func offset(onPhoto: Bool) -> CGSize {
        onPhoto ? .zero : CGSize(width: 4, height: -4)
    }

    /// The dot with its ring on a photo, in the Settings cell at the top of
    /// the rail.
    static var photoDotFrame: CGRect {
        let corner = CGPoint(
            x: (cellSize.width + photoDiameter) / 2 + offset(onPhoto: true).width,
            y: (cellSize.height - photoDiameter) / 2 + offset(onPhoto: true).height
        )
        return CGRect(x: corner.x - dotDiameter, y: corner.y, width: dotDiameter, height: dotDiameter)
            .insetBy(dx: -photoRingWidth, dy: -photoRingWidth)
    }
}

enum RideSheetLayoutPolicy {
    static let standardBottomPadding: CGFloat = 12
    static let standardCompactHeight: CGFloat = 280
    static let accessibilityCompactHeight: CGFloat = 360
    static let maximumCompactHeightFraction: CGFloat = 0.72

    static func compactHeight(
        isAccessibilitySize: Bool,
        maximumHeight: CGFloat
    ) -> CGFloat {
        let preferredHeight = isAccessibilitySize
            ? accessibilityCompactHeight
            : standardCompactHeight
        return min(
            preferredHeight,
            max(maximumHeight, 0) * maximumCompactHeightFraction
        )
    }

    static func mapControlsBottomPadding(
        isRideSheetPresented: Bool,
        isCompactDetent: Bool,
        isAccessibilitySize: Bool,
        maximumHeight: CGFloat,
        safeAreaBottom: CGFloat
    ) -> CGFloat {
        guard isRideSheetPresented, isCompactDetent else {
            return standardBottomPadding
        }

        return compactHeight(
            isAccessibilitySize: isAccessibilitySize,
            maximumHeight: maximumHeight
        ) + max(safeAreaBottom, 0) + standardBottomPadding
    }
}
