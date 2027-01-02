//
//  MapView.swift
//  BikeComputer
//
//  Map display components
//

import SwiftUI
import MapKit
import CoreLocation
import Combine

// MARK: - Destination Annotation

final class DestinationAnnotation: MKPointAnnotation {
    var destination: SavedDestination?
    var calloutAddress = ""
}

/// A read-only online result, deliberately unrelated to DestinationAnnotation.
final class OnlinePOIAnnotation: MKPointAnnotation {
    let item: MKMapItem

    init(item: MKMapItem) {
        self.item = item
        super.init()
        coordinate = item.placemark.coordinate
        title = item.name
    }
}

@MainActor
enum DestinationCalloutLabel {
    static let preferredWidth: CGFloat = 240

    static func make(address: String) -> UILabel {
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.preferredMaxLayoutWidth = preferredWidth
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        update(label, address: address)
        return label
    }

    static func update(_ label: UILabel, address: String) {
        label.text = address
        label.invalidateIntrinsicContentSize()
    }
}

// MARK: - Simulated Position Annotation

class SimulatedPositionAnnotation: MKPointAnnotation {}

// MARK: - Saved Route Finish Annotation

final class SavedRouteFinishAnnotation: MKPointAnnotation {}

// MARK: - Map View Container

@MainActor
protocol MapAppearanceConfigurationTarget: AnyObject {
    var preferredConfiguration: MKMapConfiguration { get set }
}

extension MKMapView: MapAppearanceConfigurationTarget {}

@MainActor
final class MapViewControlState: ObservableObject {
    static let pitchedThreshold: CLLocationDegrees = 5
    nonisolated static let defaultPitchedAngle: CLLocationDegrees = 45

    @Published private(set) var mapView: MKMapView?
    @Published private(set) var isPitched = false
    private(set) var preferredInitialPitch = defaultPitchedAngle

    static func initialCamera(
        from camera: MKMapCamera,
        pitch: CLLocationDegrees = defaultPitchedAngle
    ) -> MKMapCamera {
        MKMapCamera(
            lookingAtCenter: camera.centerCoordinate,
            fromDistance: camera.centerCoordinateDistance,
            pitch: pitch,
            heading: camera.heading
        )
    }

    static func isPitched(_ pitch: CLLocationDegrees) -> Bool {
        pitch > pitchedThreshold
    }

    static func targetPitch(
        isCurrentlyPitched: Bool
    ) -> CLLocationDegrees {
        isCurrentlyPitched ? 0 : defaultPitchedAngle
    }

    func connect(to mapView: MKMapView) {
        if self.mapView !== mapView {
            self.mapView = mapView
        }
        updatePitch(from: mapView)
    }

    func disconnect(from mapView: MKMapView) {
        guard self.mapView === mapView else { return }
        self.mapView = nil
        isPitched = false
    }

    func updatePitch(from mapView: MKMapView) {
        let newValue = Self.isPitched(mapView.camera.pitch)
        guard newValue != isPitched else { return }
        isPitched = newValue
    }

    func togglePitch() {
        guard let mapView else { return }

        let currentCamera = mapView.camera
        preferredInitialPitch = Self.targetPitch(isCurrentlyPitched: isPitched)
        let camera = MKMapCamera(
            lookingAtCenter: currentCamera.centerCoordinate,
            fromDistance: currentCamera.centerCoordinateDistance,
            pitch: preferredInitialPitch,
            heading: currentCamera.heading
        )
        mapView.setCamera(camera, animated: true)
    }
}

struct MapCompassControl: UIViewRepresentable {
    @ObservedObject var controlState: MapViewControlState

    func makeUIView(context: Context) -> MKCompassButton {
        let compass = MKCompassButton(mapView: controlState.mapView)
        compass.compassVisibility = .adaptive
        return compass
    }

    func updateUIView(_ compass: MKCompassButton, context: Context) {
        compass.mapView = controlState.mapView
        compass.compassVisibility = .adaptive
    }
}

struct MapUserTrackingControl: UIViewRepresentable {
    @ObservedObject var controlState: MapViewControlState

    func makeUIView(context: Context) -> MKUserTrackingButton {
        let button = MKUserTrackingButton(mapView: controlState.mapView)
        // The shared control rail supplies the background and shadow.
        button.backgroundColor = .clear
        button.layer.shadowOpacity = 0
        return button
    }

    func updateUIView(_ button: MKUserTrackingButton, context: Context) {
        button.mapView = controlState.mapView
    }
}

/// A part of a route line the rider walks or crosses by ferry, marked along
/// the line: dots for a walk, dashes for a ferry. Render input only.
struct MapRouteStretch: Equatable {
    enum Kind: Equatable {
        case walk
        case ferry
    }

    let kind: Kind
    let polyline: MKPolyline

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && lhs.polyline === rhs.polyline
    }
}

/// Render input only; identity wraps the full UUID/revision/content-hash value.
/// The map does not load archives, convert coordinates, or own navigation.
struct MapSavedRouteOverlay {
    let identity: AnyHashable
    let polyline: MKPolyline
    /// Separate lines keep gaps in recordings across workout pauses.
    var additionalSegments: [MKPolyline] = []

    var bounds: MKMapRect {
        additionalSegments.reduce(polyline.boundingMapRect) { $0.union($1.boundingMapRect) }
    }

    /// Where a saved Bicino route is walked or crosses by ferry.
    var stretches: [MapRouteStretch] = []

    var finishCoordinate: CLLocationCoordinate2D {
        let polyline = additionalSegments.last ?? self.polyline
        guard polyline.pointCount > 0 else { return polyline.coordinate }

        var coordinate = CLLocationCoordinate2D()
        polyline.getCoordinates(
            &coordinate,
            range: NSRange(location: polyline.pointCount - 1, length: 1)
        )
        return coordinate
    }
}

struct MapRouteAlternative: Identifiable, Equatable {
    let id: UUID
    let route: MKRoute

    static func == (
        lhs: MapRouteAlternative,
        rhs: MapRouteAlternative
    ) -> Bool {
        lhs.id == rhs.id && lhs.route === rhs.route
    }
}

struct MapRouteSelectionCandidate {
    let id: UUID
    let points: [CGPoint]
}

enum MapRouteSelectionPolicy {
    static let hitTolerance: CGFloat = 24
    private static let overlapTolerance: CGFloat = 2

    static func routeID(
        nearestTo tapPoint: CGPoint,
        candidates: [MapRouteSelectionCandidate],
        preferredRouteID: UUID? = nil,
        tolerance: CGFloat = hitTolerance
    ) -> UUID? {
        guard tolerance >= 0 else { return nil }

        let matches = candidates.compactMap { candidate in
            minimumDistance(from: tapPoint, to: candidate.points).map {
                (id: candidate.id, distance: $0)
            }
        }.filter {
            $0.distance <= tolerance
        }
        guard let nearest = matches.min(by: {
            $0.distance < $1.distance
        }) else {
            return nil
        }

        if let preferredRouteID,
           let preferred = matches.first(where: {
               $0.id == preferredRouteID
           }), preferred.distance <= nearest.distance + overlapTolerance {
            return preferred.id
        }
        return nearest.id
    }

    private static func minimumDistance(
        from point: CGPoint,
        to polyline: [CGPoint]
    ) -> CGFloat? {
        guard let first = polyline.first else { return nil }
        guard polyline.count > 1 else {
            return hypot(point.x - first.x, point.y - first.y)
        }

        return zip(polyline, polyline.dropFirst()).reduce(nil) {
            (nearest: CGFloat?, segment) in
            let distance = distance(
                from: point,
                toSegmentFrom: segment.0,
                to: segment.1
            )
            return min(nearest ?? distance, distance)
        }
    }

    private static func distance(
        from point: CGPoint,
        toSegmentFrom start: CGPoint,
        to end: CGPoint
    ) -> CGFloat {
        let deltaX = end.x - start.x
        let deltaY = end.y - start.y
        let lengthSquared = deltaX * deltaX + deltaY * deltaY
        guard lengthSquared > 0 else {
            return hypot(point.x - start.x, point.y - start.y)
        }

        let projection = (
            (point.x - start.x) * deltaX +
                (point.y - start.y) * deltaY
        ) / lengthSquared
        let clampedProjection = min(max(projection, 0), 1)
        let nearestPoint = CGPoint(
            x: start.x + clampedProjection * deltaX,
            y: start.y + clampedProjection * deltaY
        )
        return hypot(
            point.x - nearestPoint.x,
            point.y - nearestPoint.y
        )
    }
}

struct MapViewContainer: UIViewRepresentable {
    let appearance: IPhoneMapAppearance
    let controlState: MapViewControlState
    let location: CLLocation?
    let route: MKRoute?
    let routeAlternatives: [MapRouteAlternative]
    let selectedRouteAlternativeID: UUID?
    let routePlanningBottomPadding: CGFloat
    let simulatedPosition: CLLocationCoordinate2D?
    let isSimulationMode: Bool
    let isNavigating: Bool
    let isUserLocationAuthorized: Bool
    let offlineMapSelectionFrame: CGRect?
    let onMapTapped: (() -> Void)?
    let onRouteAlternativeSelected: ((UUID) -> Void)?
    let onOfflineMapSelectionBoundsChanged: ((OfflineMapBounds) -> Void)?
    let onDestinationSelected: ((SavedDestination, CLLocation?) -> Void)?
    var savedRoutePreview: MapSavedRouteOverlay? = nil
    var savedRoutePreviewBottomPadding: CGFloat? = 220
    var isRouteCalculationActive = false
    var topographyOverlay: MKTileOverlay? = nil
    var bikeLanesOverlay: MKTileOverlay? = nil
    var offlineNavigationPolyline: MKPolyline? = nil
    /// The walked and ferry parts of the saved route being navigated.
    var offlineNavigationStretches: [MapRouteStretch] = []
    /// A temporary bicycle detour back to the saved route, drawn on top of it.
    var detourPolyline: MKPolyline? = nil
    var socialRiders: [SocialRider] = []
    var socialPhotos: [String: UIImage] = [:]
    var socialMarkerStyle = SocialMapMarkerStyle()
    var onlinePOIItems: [MKMapItem] = []
    var selectedOnlinePOI: MKMapItem? = nil
    var isOnlinePOISearchActive = false
    var onOnlinePOISelected: ((MKMapItem?) -> Void)? = nil
    /// Create a Route on the main map: its stops and planned route.
    var routeCreation: MapRouteCreation? = nil
    var routeCreationBottomPadding: CGFloat? = nil
    var routeCreationLeadingPadding: CGFloat = 0
    /// While creating a route, touch and hold adds a stop instead of a pin.
    var onRouteCreationLongPress: ((CLLocationCoordinate2D) -> Void)? = nil
    var onRouteCreationStopRemoval: ((UUID) -> Void)? = nil
    /// Tapping a lighter Create a Route alternative passes its route ID.
    var onRouteCreationAlternativeSelected: ((UUID) -> Void)? = nil

    private var visibleSavedRoutePreview: MapSavedRouteOverlay? {
        let content = SavedRouteMapPolicy.content(
            isNavigating: isNavigating,
            hasCalculatedRoute: route != nil,
            hasRouteAlternatives: !routeAlternatives.isEmpty,
            isCalculating: isRouteCalculationActive,
            hasSavedRoute: savedRoutePreview != nil,
            isOfflineMapSelectionActive: offlineMapSelectionFrame != nil
        )
        return content == .savedRoute ? savedRoutePreview : nil
    }
    
    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.isPitchEnabled = true
        if #available(iOS 17.0, macCatalyst 17.0, *) {
            mapView.pitchButtonVisibility = .hidden
        }
        context.coordinator.applyAppearanceIfNeeded(
            appearance,
            to: mapView
        )
        mapView.setCamera(MapViewControlState.initialCamera(
            from: mapView.camera, pitch: controlState.preferredInitialPitch
        ), animated: false)
        mapView.delegate = context.coordinator
        context.coordinator.updateTopographyOverlay(topographyOverlay, on: mapView)
        context.coordinator.updateBikeLanesOverlay(bikeLanesOverlay, on: mapView)
        mapView.showsUserLocation = isUserLocationAuthorized
        mapView.userTrackingMode = isUserLocationAuthorized &&
            visibleSavedRoutePreview == nil && routeCreation == nil && !isSimulationMode
                ? (isNavigating ? .followWithHeading : .follow) : .none
        
        // Configure map appearance
        mapView.showsCompass = false
        mapView.showsScale = true
        context.coordinator.controlState = controlState
        
        // Add long press gesture recognizer
        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.5
        mapView.addGestureRecognizer(longPress)

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        mapView.addGestureRecognizer(tap)
        
        // Store the callback in coordinator
        context.coordinator.onMapTapped = onMapTapped
        context.coordinator.onRouteAlternativeSelected =
            onRouteAlternativeSelected
        context.coordinator.onOfflineMapSelectionBoundsChanged = onOfflineMapSelectionBoundsChanged
        context.coordinator.onDestinationSelected = onDestinationSelected
        context.coordinator.isNavigating = isNavigating
        context.coordinator.isSimulationMode = isSimulationMode
        context.coordinator.isUserLocationAuthorized = isUserLocationAuthorized
        context.coordinator.simulatedPosition = simulatedPosition
        context.coordinator.isOnlinePOISearchActive = isOnlinePOISearchActive
        context.coordinator.onOnlinePOISelected = onOnlinePOISelected
        context.coordinator.onRouteCreationLongPress = onRouteCreationLongPress
        context.coordinator.onRouteCreationStopRemoval = onRouteCreationStopRemoval
        context.coordinator.onRouteCreationAlternativeSelected = onRouteCreationAlternativeSelected

        DispatchQueue.main.async {
            controlState.connect(to: mapView)
        }
        
        return mapView
    }
    
    func updateUIView(_ uiView: MKMapView, context: Context) {
        context.coordinator.isOnlinePOISearchActive = isOnlinePOISearchActive
        context.coordinator.onOnlinePOISelected = onOnlinePOISelected
        context.coordinator.onRouteCreationLongPress = onRouteCreationLongPress
        context.coordinator.onRouteCreationStopRemoval = onRouteCreationStopRemoval
        context.coordinator.onRouteCreationAlternativeSelected = onRouteCreationAlternativeSelected
        context.coordinator.socialLayer.update(on: uiView, riders: socialRiders, photos: socialPhotos,
                                              location: location, style: socialMarkerStyle)
        context.coordinator.updateTopographyOverlay(topographyOverlay, on: uiView)
        context.coordinator.updateBikeLanesOverlay(bikeLanesOverlay, on: uiView)
        context.coordinator.applyAppearanceIfNeeded(
            appearance,
            to: uiView
        )
        let isOfflineMapSelectionActive = offlineMapSelectionFrame != nil
        // Use the incoming preview, not the old coordinator state: clearing a
        // preview must restore tracking, while showing one must block an
        // initial-location update before the overlay has been installed.
        let otherFreePanActive = context.coordinator.isFreePanActive(
            mapView: uiView,
            isOfflineMapSelectionActive: isOfflineMapSelectionActive,
            includesSavedRoutePreview: false
        )
        let preview = visibleSavedRoutePreview
        let isFreePanActive = otherFreePanActive || preview != nil || routeCreation != nil
        let shouldResetTracking = context.coordinator.isNavigating != isNavigating ||
            (!context.coordinator.isUserLocationAuthorized && isUserLocationAuthorized) ||
            (context.coordinator.isSimulationMode && !isSimulationMode)

        // Store reference to map view in coordinator
        context.coordinator.mapView = uiView
        context.coordinator.controlState = controlState
        context.coordinator.onMapTapped = onMapTapped
        context.coordinator.onRouteAlternativeSelected =
            onRouteAlternativeSelected
        context.coordinator.offlineMapSelectionFrame = offlineMapSelectionFrame
        context.coordinator.onOfflineMapSelectionBoundsChanged = onOfflineMapSelectionBoundsChanged
        context.coordinator.onDestinationSelected = onDestinationSelected
        context.coordinator.isNavigating = isNavigating
        context.coordinator.isSimulationMode = isSimulationMode
        context.coordinator.isUserLocationAuthorized = isUserLocationAuthorized
        context.coordinator.simulatedPosition = simulatedPosition
        if controlState.mapView !== uiView {
            DispatchQueue.main.async {
                controlState.connect(to: uiView)
            }
        }
        context.coordinator.updateOfflineMapSelectionBounds()
        
        context.coordinator.updateInitialRegionIfNeeded(
            mapView: uiView,
            location: location,
            simulatedPosition: simulatedPosition,
            isSimulationMode: isSimulationMode,
            isFreePanActive: isFreePanActive
        )
        
        context.coordinator.updateRouteOverlays(
            on: uiView,
            route: route,
            alternatives: routeAlternatives,
            selectedAlternativeID: selectedRouteAlternativeID,
            routePlanningBottomPadding: routePlanningBottomPadding,
            location: location,
            simulatedPosition: simulatedPosition,
            isSimulationMode: isSimulationMode,
            isNavigating: isNavigating,
            isUserLocationAuthorized: isUserLocationAuthorized,
            isFreePanActive: otherFreePanActive,
            savedRoutePreview: preview,
            savedRoutePreviewBottomPadding: savedRoutePreviewBottomPadding,
            isRouteCalculationActive: isRouteCalculationActive,
            offlineNavigationPolyline: offlineNavigationPolyline,
            offlineNavigationStretches: offlineNavigationStretches
        )
        context.coordinator.updateDetourOverlay(isNavigating ? detourPolyline : nil, on: uiView)
        if routeCreation != nil, !isNavigating, !context.coordinator.routeCreationLayer.isActive {
            // A Navigate Here pin dropped earlier is not part of the new route.
            uiView.removeAnnotations(uiView.annotations.filter { $0 is DestinationAnnotation })
        }
        let endedRouteCreation = context.coordinator.routeCreationLayer.update(
            isNavigating ? nil : routeCreation,
            on: uiView,
            bottomPadding: routeCreationBottomPadding,
            leadingPadding: routeCreationLeadingPadding
        )
        if endedRouteCreation, preview == nil, !isNavigating, route == nil, routeAlternatives.isEmpty {
            // Discarding a route returns the map to the rider, like hiding a
            // saved-route preview; saving one shows its preview instead.
            context.coordinator.finishNavigationTracking(
                mapView: uiView,
                isUserLocationAuthorized: isUserLocationAuthorized,
                isFreePanActive: context.coordinator.isFreePanActive(
                    mapView: uiView,
                    isOfflineMapSelectionActive: isOfflineMapSelectionActive,
                    includesSavedRoutePreview: false
                )
            )
        }
        
        // Update simulated position
        let existingSimAnnotations = uiView.annotations.filter { $0 is SimulatedPositionAnnotation }
        
        if isSimulationMode, let simPos = simulatedPosition {
            // The simulated position and course own the camera: MapKit
            // tracking would re-enable the real user location and swing the
            // camera between the phone's compass and the simulated course.
            if uiView.userTrackingMode != .none {
                uiView.setUserTrackingMode(.none, animated: false)
            }
            // Hide real user location
            if uiView.showsUserLocation {
                uiView.showsUserLocation = false
            }
            context.coordinator.updateSimulatedNavigationCamera(
                mapView: uiView,
                coordinate: simPos,
                isFreePanActive: isFreePanActive,
                animated: true
            )
            
            // Update or add annotation
            if let annotation = existingSimAnnotations.first as? SimulatedPositionAnnotation {
                // Animate coordinate change
                UIView.animate(withDuration: 1.0) {
                    annotation.coordinate = simPos
                }
            } else {
                let annotation = SimulatedPositionAnnotation()
                annotation.coordinate = simPos
                annotation.title = String(localized: "Simulated Position")
                uiView.addAnnotation(annotation)
            }
        } else {
            if isUserLocationAuthorized {
                if !uiView.showsUserLocation {
                    uiView.showsUserLocation = true
                }
                context.coordinator.updateUserTrackingMode(
                    mapView: uiView,
                    isNavigating: isNavigating,
                    isOfflineMapSelectionActive: isOfflineMapSelectionActive,
                    preservesCurrentTracking: !shouldResetTracking
                )
            } else {
                if uiView.showsUserLocation {
                    uiView.showsUserLocation = false
                }
                if uiView.userTrackingMode != .none {
                    uiView.setUserTrackingMode(.none, animated: false)
                }
            }
            // Remove sim annotation if present
            if !existingSimAnnotations.isEmpty {
                uiView.removeAnnotations(existingSimAnnotations)
            }
        }
        context.coordinator.refreshContourLabels(on: uiView)
        context.coordinator.updateOnlinePOIs(
            onlinePOIItems, selected: selectedOnlinePOI, on: uiView,
            bottomPadding: routePlanningBottomPadding
        )
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    static func dismantleUIView(
        _ uiView: MKMapView,
        coordinator: Coordinator
    ) {
        coordinator.socialLayer.clear()
        coordinator.removeSavedRouteOverlay(from: uiView)
        coordinator.routeCreationLayer.clear(from: uiView)
        coordinator.updateTopographyOverlay(nil, on: uiView)
        coordinator.updateBikeLanesOverlay(nil, on: uiView)
        coordinator.controlState?.disconnect(from: uiView)
    }
    
    class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        let socialLayer = SocialMapLayer()
        let routeCreationLayer = RouteCreationMapLayer()
        var onRouteCreationLongPress: ((CLLocationCoordinate2D) -> Void)?
        var onRouteCreationStopRemoval: ((UUID) -> Void)?
        var onRouteCreationAlternativeSelected: ((UUID) -> Void)?
        var isOnlinePOISearchActive = false
        var onOnlinePOISelected: ((MKMapItem?) -> Void)?
        private var focusedOnlinePOI: MKMapItem?
        private var wasOnlinePOISearchActive = false

        func updateOnlinePOIs(_ items: [MKMapItem], selected: MKMapItem?,
                              on mapView: MKMapView, bottomPadding: CGFloat) {
            let didFinishSearch = wasOnlinePOISearchActive && !isOnlinePOISearchActive
            wasOnlinePOISearchActive = isOnlinePOISearchActive
            let existing = mapView.annotations.compactMap { $0 as? OnlinePOIAnnotation }
            mapView.removeAnnotations(existing.filter { annotation in
                !items.contains { $0 === annotation.item }
            })
            for item in items where !existing.contains(where: { $0.item === item }) {
                mapView.addAnnotation(OnlinePOIAnnotation(item: item))
            }
            if isOnlinePOISearchActive {
                mapView.setUserTrackingMode(.none, animated: false)
                mapView.removeAnnotations(mapView.annotations.filter { $0 is DestinationAnnotation })
            } else if didFinishSearch && !isFreePanActive(
                mapView: mapView, isOfflineMapSelectionActive: offlineMapSelectionFrame != nil
            ) {
                if isSimulationMode, let simulatedPosition {
                    updateNavigationCamera(mapView: mapView, coordinate: simulatedPosition, animated: true)
                } else if isUserLocationAuthorized {
                    updateUserTrackingMode(mapView: mapView, isNavigating: isNavigating,
                                           isOfflineMapSelectionActive: false)
                }
            }
            guard focusedOnlinePOI !== selected else { return }
            focusedOnlinePOI = selected
            if selected == nil {
                for annotation in mapView.selectedAnnotations where annotation is OnlinePOIAnnotation {
                    mapView.deselectAnnotation(annotation, animated: false)
                }
            }
            guard let selected,
                  let annotation = mapView.annotations.compactMap({ $0 as? OnlinePOIAnnotation })
                    .first(where: { $0.item === selected }) else { return }
            mapView.selectAnnotation(annotation, animated: true)
            let point = MKMapPoint(annotation.coordinate)
            let meters = MKMapPointsPerMeterAtLatitude(annotation.coordinate.latitude) * 150
            mapView.setVisibleMapRect(
                MKMapRect(x: point.x - meters, y: point.y - meters, width: meters * 2, height: meters * 2),
                edgePadding: UIEdgeInsets(top: 70, left: 40,
                    bottom: min(max(bottomPadding, mapView.bounds.height * 0.68),
                                max(0, mapView.bounds.height - 120)), right: 40),
                animated: true
            )
        }

        private let contourLabels = BicinoContourLabels()
        private var displayedTopographyOverlay: MKTileOverlay?
        private var displayedBikeLanesOverlay: MKTileOverlay?
#if DEBUG
        private var contourDiagnosticCount = 0
#endif

        func updateTopographyOverlay(_ overlay: MKTileOverlay?, on mapView: MKMapView) {
            guard displayedTopographyOverlay !== overlay else { return }
            if let displayedTopographyOverlay {
                (displayedTopographyOverlay as? BicinoTopographyTileOverlay)?
                    .cancelPendingLoads()
                mapView.removeOverlay(displayedTopographyOverlay)
            }
            contourLabels.clear(on: mapView)
            displayedTopographyOverlay = overlay
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--contour-tile-diagnostics") {
                print("ContourOverlay instance=\((overlay as? BicinoTopographyTileOverlay)?.diagnosticID ?? "none")")
            }
#endif
            contourLabels.update(on: mapView, overlay: overlay as? BicinoTopographyTileOverlay)
            if let overlay { mapView.insertOverlay(overlay, at: 0, level: .aboveRoads) }
            // Navigation and saved-route overlays retain their own ownership.
            // No camera, tracking, selection or route state changes here.
        }
        /// Bike lanes sit above contours and below every route, whichever
        /// layer was turned on first. Contours always go in at index 0.
        func updateBikeLanesOverlay(_ overlay: MKTileOverlay?, on mapView: MKMapView) {
            guard displayedBikeLanesOverlay !== overlay else { return }
            if let displayedBikeLanesOverlay { mapView.removeOverlay(displayedBikeLanesOverlay) }
            displayedBikeLanesOverlay = overlay
            guard let overlay else { return }
            // Set the zoom state before MapKit asks for the renderer.
            (overlay as? BikeLanesTileOverlay)?.updateZoom(BikeLanesZoomRange.centerZoomLevel(of: mapView))
            if let contours = displayedTopographyOverlay,
               mapView.overlays.contains(where: { $0 === contours }) {
                mapView.insertOverlay(overlay, above: contours)
            } else {
                mapView.insertOverlay(overlay, at: 0, level: .aboveRoads)
            }
        }

        /// Shows or hides bike lanes as the map crosses the zoom threshold.
        /// The overlay stays on the map either way.
        func updateBikeLanesZoom(on mapView: MKMapView) {
            guard let overlay = displayedBikeLanesOverlay as? BikeLanesTileOverlay else { return }
            let zoom = BikeLanesZoomRange.centerZoomLevel(of: mapView)
            guard overlay.updateZoom(zoom) else { return }
            BikeLanesTileDiagnostics.noteZoom(zoom, shown: overlay.isShownAtCurrentZoom)
            (mapView.renderer(for: overlay) as? BikeLanesTileRenderer)?.zoomVisibilityChanged()
        }

        func refreshContourLabels(on mapView: MKMapView) {
            contourLabels.update(on: mapView, overlay: displayedTopographyOverlay as? BicinoTopographyTileOverlay)
        }

        typealias AddressResolver = @MainActor (CLLocation) async -> String?

        var lastRoute: MKRoute?
        private(set) var lastOfflineNavigationPolyline: MKPolyline?
        private(set) var lastOfflineNavigationStretches: [MapRouteStretch] = []
        private(set) var displayedDetourOverlay: MKPolyline?
        private let navigationRouteLineWidth: CGFloat = 6
        /// System blue washed out toward the map: lighter in light mode,
        /// dimmer in dark mode. Opaque, so overlapping alternatives don't
        /// darken where they share a road.
        static let savedRouteLineWidth: CGFloat = 4

        /// White marks along a blue route line where the rider is off the
        /// bike: dots for a walk, dashes for a ferry, sized to the line. The
        /// dashed renderer scales its stroke and its pattern with the display
        /// density. On an iPhone 16 Pro Max a width of 1 drew 2 pt dots and
        /// a gap of 7 drew 21 pt, so both are divided by it: on a 6 pt line,
        /// dots of about 3.5 pt every 9 pt and dashes of 8 pt.
        static func applyStretchStyle(
            _ renderer: MKPolylineRenderer,
            kind: MapRouteStretch.Kind,
            routeLineWidth: CGFloat,
            displayScale: CGFloat
        ) {
            let scale = max(displayScale, 1)
            let share: CGFloat = kind == .walk ? 0.875 : 0.625
            renderer.strokeColor = .white
            renderer.lineWidth = routeLineWidth * share / scale
            renderer.lineDashPattern = kind == .walk
                ? [0.01, NSNumber(value: 9 / Double(scale))]
                : [NSNumber(value: 8 / Double(scale)), NSNumber(value: 7 / Double(scale))]
            renderer.alpha = 1
        }

        static let alternativeRouteColor = UIColor { traits in
            let blue = UIColor.systemBlue.resolvedColor(with: traits)
            let toward: CGFloat = traits.userInterfaceStyle == .dark ? 0.15 : 1
            var red: CGFloat = 0, green: CGFloat = 0, blueComponent: CGFloat = 0, alpha: CGFloat = 0
            blue.getRed(&red, green: &green, blue: &blueComponent, alpha: &alpha)
            let mix: (CGFloat) -> CGFloat = { $0 + (toward - $0) * 0.5 }
            return UIColor(red: mix(red), green: mix(green), blue: mix(blueComponent), alpha: 1)
        }

        /// The saved route stays drawn; the detour is a separate dashed line
        /// above it, removed as soon as the rider rejoins.
        func updateDetourOverlay(_ polyline: MKPolyline?, on mapView: MKMapView) {
            guard displayedDetourOverlay !== polyline else { return }
            if let displayedDetourOverlay { mapView.removeOverlay(displayedDetourOverlay) }
            displayedDetourOverlay = polyline
            if let polyline { mapView.addOverlay(polyline, level: .aboveRoads) }
        }
        var lastRouteAlternatives: [MapRouteAlternative] = []
        var selectedRouteAlternativeID: UUID?
        var mapView: MKMapView?
        weak var controlState: MapViewControlState?
        var onMapTapped: (() -> Void)?
        var onRouteAlternativeSelected: ((UUID) -> Void)?
        var offlineMapSelectionFrame: CGRect?
        var onOfflineMapSelectionBoundsChanged: ((OfflineMapBounds) -> Void)?
        var onDestinationSelected: ((SavedDestination, CLLocation?) -> Void)?
        var isNavigating = false
        var isSimulationMode = false
        var isUserLocationAuthorized = false
        var simulatedPosition: CLLocationCoordinate2D?
        var hasSetInitialRegion = false
        private(set) var lastAppliedAppearance: IPhoneMapAppearance?
        private(set) var displayedSavedRouteIdentity: AnyHashable?
        private var additionalSegments: [MKPolyline] = []
        private(set) var displayedSavedRouteOverlay: MKPolyline?
        private(set) var displayedSavedRouteFinishAnnotation: SavedRouteFinishAnnotation?
        private(set) var displayedSavedRouteStretches: [MapRouteStretch] = []
        private var savedRouteCamera = SavedRouteMapCameraState<AnyHashable>()
        private var routeOverlays: [MKPolyline] = []
        private var lastNavigationCoordinate: CLLocationCoordinate2D?
        private var lastNavigationHeading: CLLocationDirection = 0
        private var routeAlternativeIDsByOverlay:
            [ObjectIdentifier: UUID] = [:]
        private var reverseGeocodingTask: Task<Void, Never>?
        private let addressResolver: AddressResolver?

        override convenience init() {
            self.init(addressResolver: nil)
        }

        init(addressResolver: AddressResolver?) {
            self.addressResolver = addressResolver
            super.init()
        }

        func applyAppearanceIfNeeded(
            _ appearance: IPhoneMapAppearance,
            to target: any MapAppearanceConfigurationTarget
        ) {
            guard appearance != lastAppliedAppearance else { return }

            target.preferredConfiguration = appearance.makeConfiguration()
            lastAppliedAppearance = appearance
        }

        func updateUserTrackingMode(
            mapView: MKMapView,
            isNavigating: Bool,
            isOfflineMapSelectionActive: Bool,
            preservesCurrentTracking: Bool = false,
            animated: Bool = true
        ) {
            let isDestinationSelectionActive = mapView.selectedAnnotations.contains {
                $0 is DestinationAnnotation
            }
            let desiredTrackingBehavior = MapTrackingPolicy.desiredMode(
                isNavigating: isNavigating,
                isSimulationMode: isSimulationMode,
                isOfflineMapSelectionActive: isOfflineMapSelectionActive ||
                    displayedSavedRouteOverlay != nil || isOnlinePOISearchActive ||
                    routeCreationLayer.isActive,
                isDestinationSelectionActive: isDestinationSelectionActive
            )

            let desiredTrackingMode: MKUserTrackingMode
            switch desiredTrackingBehavior {
            case .none:
                desiredTrackingMode = .none
            case .follow:
                desiredTrackingMode = .follow
            case .followWithHeading:
                desiredTrackingMode = .followWithHeading
            }

            let currentTrackingBehavior: MapTrackingBehavior
            switch mapView.userTrackingMode {
            case .none:
                currentTrackingBehavior = .none
            case .follow:
                currentTrackingBehavior = .follow
            case .followWithHeading:
                currentTrackingBehavior = .followWithHeading
            @unknown default:
                currentTrackingBehavior = .none
            }

            guard MapTrackingPolicy.shouldApplyDesiredMode(
                currentMode: currentTrackingBehavior,
                desiredMode: desiredTrackingBehavior,
                preservesCurrentTracking: preservesCurrentTracking
            ) else { return }

            mapView.setUserTrackingMode(desiredTrackingMode, animated: animated)
        }

        func isFreePanActive(
            mapView: MKMapView,
            isOfflineMapSelectionActive: Bool,
            includesSavedRoutePreview: Bool = true
        ) -> Bool {
            isOnlinePOISearchActive || routeCreationLayer.isActive ||
                (includesSavedRoutePreview && displayedSavedRouteOverlay != nil) ||
                isOfflineMapSelectionActive || mapView.selectedAnnotations.contains {
                    $0 is DestinationAnnotation
                }
        }

        func updateInitialRegionIfNeeded(
            mapView: MKMapView,
            location: CLLocation?,
            simulatedPosition: CLLocationCoordinate2D?,
            isSimulationMode: Bool,
            isFreePanActive: Bool
        ) {
            guard !isFreePanActive,
                  let location,
                  !hasSetInitialRegion,
                  lastRoute == nil, lastOfflineNavigationPolyline == nil else { return }

            var center = isSimulationMode ? (simulatedPosition ?? location.coordinate) : location.coordinate

            // Apple Maps displays mainland-China coordinates in GCJ-02. Simulated
            // route positions already use MapKit's coordinate space.
            if !isSimulationMode,
               CoordinateConverter.isInChina(lat: center.latitude, lon: center.longitude) {
                center = CoordinateConverter.wgs84ToGCJ02(coordinate: center)
            }

#if DEBUG
            // Lab-only camera presets exercise the real MapKit renderer on a
            // physical phone without synthesizing unsupported pinch gestures.
            let prefix = "--contour-test-zoom="
            if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(prefix) }),
               let zoom = Double(argument.dropFirst(prefix.count)), zoom.isFinite,
               (7...22).contains(zoom), mapView.bounds.width > 0, mapView.bounds.height > 0 {
                let point = MKMapPoint(center)
                let width = MKMapSize.world.width * mapView.bounds.width / (256 * pow(2, zoom))
                let height = width * mapView.bounds.height / mapView.bounds.width
                mapView.setVisibleMapRect(MKMapRect(
                    x: point.x - width / 2, y: point.y - height / 2,
                    width: width, height: height), animated: false)
                hasSetInitialRegion = true
                return
            }
#endif

            let region = MKCoordinateRegion(
                center: center,
                span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
            )
            mapView.setRegion(region, animated: false)
            // World-scale views can clamp pitch. Apply the initial preference
            // again after the first location establishes a useful local scale.
            // Later GPS updates never reset the rider's chosen camera.
            mapView.setCamera(MapViewControlState.initialCamera(
                from: mapView.camera,
                pitch: controlState?.preferredInitialPitch
                    ?? MapViewControlState.defaultPitchedAngle
            ), animated: false)
            hasSetInitialRegion = true
            if !isSimulationMode, isUserLocationAuthorized {
                // Initial camera changes can stop MapKit follow. Restore it once,
                // after the first GPS fix; later updates still preserve manual pan.
                updateUserTrackingMode(
                    mapView: mapView,
                    isNavigating: isNavigating,
                    isOfflineMapSelectionActive: false,
                    animated: false
                )
            }
        }

        func finishNavigationTracking(
            mapView: MKMapView,
            isUserLocationAuthorized: Bool,
            isFreePanActive: Bool
        ) {
            mapView.showsUserLocation = isUserLocationAuthorized

            if isFreePanActive {
                if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                }
            } else {
                let desiredMode: MKUserTrackingMode = isUserLocationAuthorized ? .follow : .none
                if mapView.userTrackingMode != desiredMode {
                    mapView.setUserTrackingMode(desiredMode, animated: false)
                }
                hasSetInitialRegion = false
            }

            resetNavigationCamera()
        }

        func updateOfflineMapSelectionBounds() {
            guard let mapView,
                  let frame = offlineMapSelectionFrame,
                  frame.width > 0,
                  frame.height > 0 else {
                return
            }

            let topLeft = mapView.convert(CGPoint(x: frame.minX, y: frame.minY), toCoordinateFrom: mapView)
            let bottomRight = mapView.convert(CGPoint(x: frame.maxX, y: frame.maxY), toCoordinateFrom: mapView)
            let bounds = OfflineMapBounds(
                minLon: min(topLeft.longitude, bottomRight.longitude),
                minLat: min(topLeft.latitude, bottomRight.latitude),
                maxLon: max(topLeft.longitude, bottomRight.longitude),
                maxLat: max(topLeft.latitude, bottomRight.latitude)
            )

            DispatchQueue.main.async { [onOfflineMapSelectionBoundsChanged] in
                onOfflineMapSelectionBoundsChanged?(bounds)
            }
        }

        func updateRouteOverlays(
            on mapView: MKMapView,
            route: MKRoute?,
            alternatives: [MapRouteAlternative],
            selectedAlternativeID: UUID?,
            routePlanningBottomPadding: CGFloat,
            location: CLLocation?,
            simulatedPosition: CLLocationCoordinate2D?,
            isSimulationMode: Bool,
            isNavigating: Bool,
            isUserLocationAuthorized: Bool,
            isFreePanActive: Bool,
            savedRoutePreview: MapSavedRouteOverlay? = nil,
            savedRoutePreviewBottomPadding: CGFloat? = 220,
            isRouteCalculationActive: Bool = false,
            offlineNavigationPolyline: MKPolyline? = nil,
            offlineNavigationStretches: [MapRouteStretch] = []
        ) {
            // Navigation wins even if an alternatives callback arrives late.
            let alternatives = isNavigating ? [] : alternatives
            let offlinePolyline = isNavigating && route == nil ? offlineNavigationPolyline : nil
            let offlineStretches = offlinePolyline == nil ? [] : offlineNavigationStretches
            let content = SavedRouteMapPolicy.content(
                isNavigating: isNavigating,
                hasCalculatedRoute: route != nil,
                hasRouteAlternatives: !alternatives.isEmpty,
                isCalculating: isRouteCalculationActive,
                hasSavedRoute: savedRoutePreview != nil,
                isOfflineMapSelectionActive: offlineMapSelectionFrame != nil
            )
            let preview = content == .savedRoute ? savedRoutePreview : nil
            let removedSavedRoute = preview == nil
                ? removeSavedRouteOverlay(from: mapView) : false
            let activeRouteMatches =
                (lastRoute == nil && route == nil) || lastRoute === route
            let routeContentChanged =
                !activeRouteMatches || lastRouteAlternatives != alternatives ||
                    lastOfflineNavigationPolyline !== offlinePolyline ||
                    lastOfflineNavigationStretches != offlineStretches
            let hadRouteContent = lastRoute != nil || lastOfflineNavigationPolyline != nil ||
                !lastRouteAlternatives.isEmpty

            if routeContentChanged {
                installRouteOverlays(
                    route: route,
                    alternatives: alternatives,
                    selectedAlternativeID: selectedAlternativeID,
                    on: mapView,
                    offlineNavigationPolyline: offlinePolyline,
                    offlineNavigationStretches: offlineStretches
                )
            }

            if let preview {
                updateSavedRouteOverlay(
                    preview,
                    on: mapView,
                    bottomPadding: savedRoutePreviewBottomPadding
                )
                return
            }

            if !routeContentChanged {
                updateSelectedRouteAlternative(
                    selectedAlternativeID,
                    on: mapView
                )
                if removedSavedRoute {
                    finishNavigationTracking(
                        mapView: mapView,
                        isUserLocationAuthorized: isUserLocationAuthorized,
                        isFreePanActive: isFreePanActive
                    )
                }
                return
            }

            if !alternatives.isEmpty {
                configureRouteAlternativesCamera(
                    mapView: mapView,
                    alternatives: alternatives,
                    bottomPadding: routePlanningBottomPadding,
                    isFreePanActive: isFreePanActive
                )
                removeSimulationAnnotations(from: mapView)
            } else if let route {
                configureRouteCamera(
                    mapView: mapView,
                    route: route,
                    location: location,
                    simulatedPosition: simulatedPosition,
                    isSimulationMode: isSimulationMode,
                    isNavigating: isNavigating,
                    isFreePanActive: isFreePanActive
                )
                removeSimulationAnnotations(from: mapView)
            } else if let offlinePolyline {
                if isUserLocationAuthorized && !isFreePanActive {
                    mapView.setUserTrackingMode(.followWithHeading, animated: true)
                } else if !isFreePanActive {
                    mapView.setVisibleMapRect(offlinePolyline.boundingMapRect,
                        edgePadding: UIEdgeInsets(top: 140, left: 48, bottom: 160, right: 48),
                        animated: true)
                }
                removeSimulationAnnotations(from: mapView)
            } else if hadRouteContent {
                let destinationAnnotations = mapView.annotations.filter {
                    $0 is DestinationAnnotation
                }
                mapView.removeAnnotations(destinationAnnotations)
                removeSimulationAnnotations(from: mapView)
                finishNavigationTracking(
                    mapView: mapView,
                    isUserLocationAuthorized: isUserLocationAuthorized,
                    isFreePanActive: isFreePanActive
                )
            }
        }

        func installRouteOverlays(
            route: MKRoute?,
            alternatives: [MapRouteAlternative],
            selectedAlternativeID: UUID?,
            on mapView: MKMapView,
            offlineNavigationPolyline: MKPolyline? = nil,
            offlineNavigationStretches: [MapRouteStretch] = []
        ) {
            // Only these polylines belong to the calculated/navigation layer.
            // In particular, never remove every overlay from the shared map.
            mapView.removeOverlays(routeOverlays)
            routeOverlays.removeAll(keepingCapacity: true)
            lastRoute = route
            lastOfflineNavigationPolyline = offlineNavigationPolyline
            // Only a saved route's own line carries its walks and ferries.
            let drawsStretches = alternatives.isEmpty && route == nil && offlineNavigationPolyline != nil
            lastOfflineNavigationStretches = drawsStretches ? offlineNavigationStretches : []
            lastRouteAlternatives = alternatives
            self.selectedRouteAlternativeID = selectedAlternativeID
            routeAlternativeIDsByOverlay.removeAll(keepingCapacity: true)

            guard !alternatives.isEmpty else {
                if let polyline = route?.polyline ?? offlineNavigationPolyline {
                    routeOverlays = [polyline]
                    mapView.addOverlay(polyline, level: .aboveRoads)
                    // The marks lie on the route line, so they are added after it.
                    let marks = lastOfflineNavigationStretches.map(\.polyline)
                    routeOverlays.append(contentsOf: marks)
                    mapView.addOverlays(marks, level: .aboveRoads)
                }
                return
            }

            for alternative in alternatives {
                routeAlternativeIDsByOverlay[
                    ObjectIdentifier(alternative.route.polyline)
                ] = alternative.id
            }
            let orderedAlternatives = alternatives.filter {
                $0.id != selectedAlternativeID
            } + alternatives.filter {
                $0.id == selectedAlternativeID
            }
            routeOverlays = orderedAlternatives.map(\.route.polyline)
            mapView.addOverlays(routeOverlays, level: .aboveRoads)
        }

        @discardableResult
        func removeSavedRouteOverlay(from mapView: MKMapView) -> Bool {
            let overlay = displayedSavedRouteOverlay
            if let overlay { mapView.removeOverlay(overlay) }
            mapView.removeOverlays(additionalSegments)
            additionalSegments = []
            mapView.removeOverlays(displayedSavedRouteStretches.map(\.polyline))
            displayedSavedRouteStretches = []
            let finishAnnotation = displayedSavedRouteFinishAnnotation
            if let finishAnnotation { mapView.removeAnnotation(finishAnnotation) }
            displayedSavedRouteOverlay = nil
            displayedSavedRouteFinishAnnotation = nil
            displayedSavedRouteIdentity = nil
            savedRouteCamera.select(nil)
            return overlay != nil || finishAnnotation != nil
        }

        private func updateSavedRouteOverlay(
            _ preview: MapSavedRouteOverlay,
            on mapView: MKMapView,
            bottomPadding: CGFloat?
        ) {
            if displayedSavedRouteIdentity != preview.identity {
                removeSavedRouteOverlay(from: mapView)
                displayedSavedRouteIdentity = preview.identity
                displayedSavedRouteOverlay = preview.polyline
                additionalSegments = preview.additionalSegments
                mapView.addOverlay(preview.polyline, level: .aboveRoads)
                mapView.addOverlays(additionalSegments, level: .aboveRoads)
                // The marks lie on the route line, so they are added after it.
                displayedSavedRouteStretches = preview.stretches
                mapView.addOverlays(preview.stretches.map(\.polyline), level: .aboveRoads)

                let finishAnnotation = SavedRouteFinishAnnotation()
                finishAnnotation.coordinate = preview.finishCoordinate
                finishAnnotation.title = String(localized: "Finish")
                displayedSavedRouteFinishAnnotation = finishAnnotation
                mapView.addAnnotation(finishAnnotation)
            }
            if mapView.userTrackingMode != .none {
                mapView.setUserTrackingMode(.none, animated: false)
            }
            // Wait for the card's actual layout before the one camera fit.
            // Subsequent location, appearance, pitch, and layout updates do not
            // refit, so manual pan/zoom remains under the user's control.
            guard let bottomPadding, bottomPadding.isFinite,
                  mapView.bounds.width > 0, mapView.bounds.height > 0,
                  savedRouteCamera.select(preview.identity) else { return }
            let bounds = preview.bounds
            let width = max(bounds.width, 100)
            let height = max(bounds.height, 100)
            let fittingBounds = MKMapRect(
                x: bounds.midX - width / 2,
                y: bounds.midY - height / 2,
                width: width,
                height: height
            )
            mapView.setVisibleMapRect(
                fittingBounds,
                edgePadding: UIEdgeInsets(
                    top: 140,
                    left: 32,
                    bottom: min(max(bottomPadding, 100), max(mapView.bounds.height - 180, 100)),
                    right: 80
                ),
                animated: true
            )
            hasSetInitialRegion = true
        }

        func updateSelectedRouteAlternative(
            _ selectedAlternativeID: UUID?,
            on mapView: MKMapView
        ) {
            guard self.selectedRouteAlternativeID != selectedAlternativeID else {
                return
            }
            self.selectedRouteAlternativeID = selectedAlternativeID

            if let selectedAlternativeID,
               let selectedOverlay = routeOverlays.first(where: {
                   routeAlternativeID(for: $0) == selectedAlternativeID
               }) {
                mapView.removeOverlay(selectedOverlay)
                mapView.addOverlay(selectedOverlay, level: .aboveRoads)
            }

            for overlay in routeOverlays {
                guard let renderer = mapView.renderer(for: overlay)
                    as? MKPolylineRenderer else {
                    continue
                }
                applyRouteStyle(renderer, for: overlay, displayScale: mapView.traitCollection.displayScale)
                renderer.setNeedsDisplay()
            }
        }

        func routeAlternativeID(
            at tapPoint: CGPoint,
            on mapView: MKMapView
        ) -> UUID? {
            let candidates = lastRouteAlternatives.map { alternative in
                MapRouteSelectionCandidate(
                    id: alternative.id,
                    points: screenPoints(
                        for: alternative.route.polyline,
                        on: mapView
                    )
                )
            }
            return MapRouteSelectionPolicy.routeID(
                nearestTo: tapPoint,
                candidates: candidates,
                preferredRouteID: selectedRouteAlternativeID
            )
        }

        private func screenPoints(
            for polyline: MKPolyline,
            on mapView: MKMapView
        ) -> [CGPoint] {
            guard polyline.pointCount > 0 else { return [] }
            var coordinates = [CLLocationCoordinate2D](
                repeating: CLLocationCoordinate2D(),
                count: polyline.pointCount
            )
            polyline.getCoordinates(
                &coordinates,
                range: NSRange(location: 0, length: polyline.pointCount)
            )
            return coordinates.map {
                mapView.convert($0, toPointTo: mapView)
            }
        }

        private func routeAlternativeID(for overlay: MKOverlay) -> UUID? {
            guard let polyline = overlay as? MKPolyline else { return nil }
            return routeAlternativeIDsByOverlay[ObjectIdentifier(polyline)]
        }

        private func removeSimulationAnnotations(from mapView: MKMapView) {
            let annotations = mapView.annotations.filter {
                $0 is SimulatedPositionAnnotation
            }
            mapView.removeAnnotations(annotations)
        }

        private func configureRouteAlternativesCamera(
            mapView: MKMapView,
            alternatives: [MapRouteAlternative],
            bottomPadding: CGFloat,
            isFreePanActive: Bool
        ) {
            guard !isFreePanActive else {
                if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                }
                return
            }
            guard let first = alternatives.first else { return }
            let boundingMapRect = alternatives.dropFirst().reduce(
                first.route.polyline.boundingMapRect
            ) { partialResult, alternative in
                partialResult.union(alternative.route.polyline.boundingMapRect)
            }
            mapView.setVisibleMapRect(
                boundingMapRect,
                edgePadding: UIEdgeInsets(
                    top: 140,
                    left: 48,
                    bottom: max(bottomPadding, 160),
                    right: 48
                ),
                animated: true
            )
        }

        func configureRouteCamera(
            mapView: MKMapView,
            route: MKRoute,
            location: CLLocation?,
            simulatedPosition: CLLocationCoordinate2D?,
            isSimulationMode: Bool,
            isNavigating: Bool,
            isFreePanActive: Bool
        ) {
            guard !isFreePanActive else {
                if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                }
                return
            }

            guard isNavigating else {
                mapView.setVisibleMapRect(
                    route.polyline.boundingMapRect,
                    edgePadding: UIEdgeInsets(top: 140, left: 48, bottom: 160, right: 48),
                    animated: true
                )
                return
            }

            if isSimulationMode, let simulatedPosition {
                updateNavigationCamera(mapView: mapView, coordinate: simulatedPosition, animated: false)
            } else {
                mapView.setUserTrackingMode(.followWithHeading, animated: true)
            }
        }

        func updateSimulatedNavigationCamera(
            mapView: MKMapView,
            coordinate: CLLocationCoordinate2D,
            isFreePanActive: Bool,
            animated: Bool
        ) {
            guard !isFreePanActive else {
                if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                }
                return
            }

            updateNavigationCamera(
                mapView: mapView,
                coordinate: coordinate,
                animated: animated
            )
        }

        func updateNavigationCamera(
            mapView: MKMapView,
            coordinate: CLLocationCoordinate2D,
            animated: Bool
        ) {
            if let previous = lastNavigationCoordinate {
                let distance = MKMapPoint(previous).distance(to: MKMapPoint(coordinate))
                if distance > 2 {
                    lastNavigationHeading = bearing(from: previous, to: coordinate)
                }
            }

            lastNavigationCoordinate = coordinate
            let camera = MKMapCamera(
                lookingAtCenter: coordinate,
                fromDistance: 520,
                pitch: 58,
                heading: lastNavigationHeading
            )
            mapView.setCamera(camera, animated: animated)
        }

        func resetNavigationCamera() {
            lastNavigationCoordinate = nil
            lastNavigationHeading = 0
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            updateBikeLanesZoom(on: mapView)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            socialLayer.layout()
            updateBikeLanesZoom(on: mapView)
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--contour-tile-diagnostics"),
               contourDiagnosticCount < 32, mapView.visibleMapRect.width > 0 {
                contourDiagnosticCount += 1
                let zoom = log2(MKMapSize.world.width * mapView.bounds.width /
                                mapView.visibleMapRect.width / 256)
                print("ContourCamera zoomEstimate=\(zoom) pitch=\(mapView.camera.pitch) heading=\(mapView.camera.heading) min=\(displayedTopographyOverlay?.minimumZ ?? -1) max=\(displayedTopographyOverlay?.maximumZ ?? -1)")
            }
#endif
            contourLabels.update(on: mapView, overlay: displayedTopographyOverlay as? BicinoTopographyTileOverlay)
            controlState?.updatePitch(from: mapView)
            updateOfflineMapSelectionBounds()
        }

        func mapView(_ mapView: MKMapView, didDeselect view: MKAnnotationView) {
            if let annotation = view.annotation as? OnlinePOIAnnotation {
                // MapKit deselects the old pin before selecting its replacement.
                // Wait for that transition, and never clear a newer selection.
                DispatchQueue.main.async { [weak self, weak mapView] in
                    guard let self, let mapView,
                          self.focusedOnlinePOI === annotation.item,
                          !mapView.selectedAnnotations.contains(where: { $0 is OnlinePOIAnnotation })
                    else { return }
                    self.focusedOnlinePOI = nil
                    self.onOnlinePOISelected?(nil)
                }
                return
            }
            guard view.annotation is DestinationAnnotation else { return }

            // MapKit reports the temporary deselection used to rebuild a
            // reverse-geocoded callout too. Defer until a synchronous reselect
            // has completed, then only resume tracking if free pan truly ended.
            DispatchQueue.main.async { [weak self, weak mapView] in
                guard let self, let mapView,
                      !self.isFreePanActive(
                          mapView: mapView,
                          isOfflineMapSelectionActive: self.offlineMapSelectionFrame != nil
                      ) else { return }

                if self.isSimulationMode, let simulatedPosition = self.simulatedPosition {
                    self.updateNavigationCamera(
                        mapView: mapView,
                        coordinate: simulatedPosition,
                        animated: true
                    )
                } else if self.isUserLocationAuthorized {
                    self.updateUserTrackingMode(
                        mapView: mapView,
                        isNavigating: self.isNavigating,
                        isOfflineMapSelectionActive: false
                    )
                }
            }
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let annotation = view.annotation as? OnlinePOIAnnotation {
                onOnlinePOISelected?(annotation.item)
            }
        }

        @objc func handleTap(_ gestureRecognizer: UITapGestureRecognizer) {
            guard gestureRecognizer.state == .ended else { return }
            if let mapView, let onRouteCreationAlternativeSelected,
               let routeID = routeCreationLayer.alternativeRouteID(
                   at: gestureRecognizer.location(in: mapView),
                   on: mapView
               ) {
                onRouteCreationAlternativeSelected(routeID)
                return
            }
            if let mapView,
               onRouteAlternativeSelected != nil,
               let routeID = routeAlternativeID(
                   at: gestureRecognizer.location(in: mapView),
                   on: mapView
               ) {
                onRouteAlternativeSelected?(routeID)
            }
            onMapTapped?()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
        
        @objc func handleLongPress(_ gestureRecognizer: UILongPressGestureRecognizer) {
            guard gestureRecognizer.state == .began, let mapView = mapView else { return }
            if let onRouteCreationLongPress {
                let coordinate = mapView.convert(
                    gestureRecognizer.location(in: mapView),
                    toCoordinateFrom: mapView
                )
                if CLLocationCoordinate2DIsValid(coordinate) {
                    onRouteCreationLongPress(coordinate)
                }
                return
            }
            guard !isOnlinePOISearchActive, onDestinationSelected != nil else { return }
            
            // Disable user tracking mode to allow free map movement
            mapView.userTrackingMode = .none
            
            let touchPoint = gestureRecognizer.location(in: mapView)
            let coordinate = mapView.convert(touchPoint, toCoordinateFrom: mapView)

            selectDestination(at: coordinate, on: mapView)
        }

        func selectDestination(at coordinate: CLLocationCoordinate2D, on mapView: MKMapView) {
            reverseGeocodingTask?.cancel()
            reverseGeocodingTask = nil
            
            // Remove any existing destination annotations
            let existingAnnotations = mapView.annotations.filter { $0 is DestinationAnnotation }
            mapView.removeAnnotations(existingAnnotations)
            
            // Add new annotation
            let annotation = DestinationAnnotation()
            annotation.coordinate = coordinate
            annotation.title = String(localized: "Navigate Here")
            annotation.calloutAddress = String(localized: "Finding address…")
            annotation.destination = SavedDestination(
                name: coordinateFallbackName(coordinate),
                coordinate: coordinate
            )
            
            mapView.addAnnotation(annotation)
            
            // Show the callout
            mapView.selectAnnotation(annotation, animated: true)

            reverseGeocode(annotation, on: mapView)
        }

        private func reverseGeocode(_ annotation: DestinationAnnotation, on mapView: MKMapView) {
            reverseGeocodingTask = Task { @MainActor [weak self, weak annotation, weak mapView] in
                guard let self, let annotation else { return }
                let location = CLLocation(
                    latitude: annotation.coordinate.latitude,
                    longitude: annotation.coordinate.longitude
                )
                let resolvedAddress: String?
                if let addressResolver = self.addressResolver {
                    resolvedAddress = await addressResolver(location)
                } else if #available(iOS 26.0, *) {
                    resolvedAddress = await self.modernAddress(for: location)
                } else {
                    resolvedAddress = await self.legacyAddress(for: location)
                }

                guard !Task.isCancelled,
                      let mapView,
                      mapView.annotations.contains(where: { $0 === annotation }) else { return }

                let fallbackName = self.coordinateFallbackName(annotation.coordinate)
                let address = resolvedAddress ?? fallbackName
                annotation.destination = SavedDestination(name: address, coordinate: annotation.coordinate)
                self.updateDestinationCallout(annotation, address: address, on: mapView)
                self.reverseGeocodingTask = nil
            }
        }

        #if HOST_TESTING
        func waitForReverseGeocodingForTesting() async {
            let task = reverseGeocodingTask
            await task?.value
        }
        #endif

        @available(iOS 26.0, *)
        private func modernAddress(for location: CLLocation) async -> String? {
            guard let request = MKReverseGeocodingRequest(location: location),
                  let mapItems = try? await request.mapItems else { return nil }
            return mapItems.first.flatMap(displayAddress(for:))
        }

        @available(iOS, introduced: 5.0, obsoleted: 26.0)
        private func legacyAddress(for location: CLLocation) async -> String? {
            guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first else {
                return nil
            }

            let components: [String?] = [
                placemark.name,
                placemark.locality,
                placemark.administrativeArea,
                placemark.postalCode,
                placemark.country
            ]
            let normalizedComponents: [String] = components.compactMap { component -> String? in
                guard let component = component?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !component.isEmpty else { return nil }
                return component
            }
            let address = normalizedComponents.reduce(into: [String]()) { result, component in
                guard !result.contains(where: { $0.caseInsensitiveCompare(component) == .orderedSame }) else { return }
                result.append(component)
            }
            .joined(separator: ", ")
            return address.isEmpty ? nil : address
        }

        @available(iOS 26.0, *)
        private func displayAddress(for mapItem: MKMapItem) -> String? {
            if let fullAddress = mapItem.addressRepresentations?
                .fullAddress(includingRegion: true, singleLine: true)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !fullAddress.isEmpty {
                return fullAddress
            }

            let name = mapItem.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            return name?.isEmpty == false ? name : nil
        }

        private func coordinateFallbackName(_ coordinate: CLLocationCoordinate2D) -> String {
            String(
                format: "Dropped Pin · %.5f, %.5f",
                locale: Locale(identifier: "en_US_POSIX"),
                coordinate.latitude,
                coordinate.longitude
            )
        }

        private func updateDestinationCallout(
            _ annotation: DestinationAnnotation,
            address: String,
            on mapView: MKMapView
        ) {
            annotation.calloutAddress = address
            guard let annotationView = mapView.view(for: annotation),
                  let addressLabel = annotationView.detailCalloutAccessoryView as? UILabel else { return }

            let calloutWasVisible = annotationView.isSelected
            DestinationCalloutLabel.update(addressLabel, address: address)

            // MapKit measures the standard callout when it first appears. The
            // placeholder is one line tall, so rebuild a visible callout after
            // reverse geocoding supplies a multiline address.
            if calloutWasVisible {
                mapView.deselectAnnotation(annotation, animated: false)
                mapView.selectAnnotation(annotation, animated: false)
            }
        }

        private func bearing(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> CLLocationDirection {
            let startLat = start.latitude * .pi / 180
            let startLon = start.longitude * .pi / 180
            let endLat = end.latitude * .pi / 180
            let endLon = end.longitude * .pi / 180
            let deltaLon = endLon - startLon
            let y = sin(deltaLon) * cos(endLat)
            let x = cos(startLat) * sin(endLat) - sin(startLat) * cos(endLat) * cos(deltaLon)
            let degrees = atan2(y, x) * 180 / .pi
            return degrees >= 0 ? degrees : degrees + 360
        }
        
        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let bikeLanes = overlay as? BikeLanesTileOverlay {
                return BikeLanesTileRenderer.make(for: bikeLanes)
            }
            if let tileOverlay = overlay as? MKTileOverlay {
                return MKTileOverlayRenderer(tileOverlay: tileOverlay)
            }
            if let polyline = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                applyRouteStyle(renderer, for: overlay, displayScale: mapView.traitCollection.displayScale)
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        private func applyRouteStyle(
            _ renderer: MKPolylineRenderer,
            for overlay: MKOverlay,
            displayScale: CGFloat
        ) {
            if overlay === displayedSavedRouteOverlay || additionalSegments.contains(where: { overlay === $0 }) {
                renderer.strokeColor = .systemBlue
                renderer.lineWidth = Self.savedRouteLineWidth
                renderer.alpha = 0.65
                return
            }
            if let stretch = displayedSavedRouteStretches.first(where: { $0.polyline === overlay }) {
                Self.applyStretchStyle(
                    renderer, kind: stretch.kind, routeLineWidth: Self.savedRouteLineWidth, displayScale: displayScale
                )
                return
            }
            if routeCreationLayer.owns(overlay) {
                renderer.strokeColor = .systemBlue
                renderer.lineWidth = navigationRouteLineWidth
                renderer.alpha = 1
                return
            }
            if routeCreationLayer.ownsAlternative(overlay) {
                // Apple Maps' look: the chosen route in blue, the others lighter.
                renderer.strokeColor = Self.alternativeRouteColor
                renderer.lineWidth = 5
                renderer.alpha = 1
                return
            }
            if let kind = routeCreationLayer.stretchKind(of: overlay) {
                Self.applyStretchStyle(
                    renderer, kind: kind, routeLineWidth: navigationRouteLineWidth, displayScale: displayScale
                )
                return
            }
            if let stretch = lastOfflineNavigationStretches.first(where: { $0.polyline === overlay }) {
                Self.applyStretchStyle(
                    renderer, kind: stretch.kind, routeLineWidth: navigationRouteLineWidth, displayScale: displayScale
                )
                return
            }
            if let detour = displayedDetourOverlay, overlay === detour {
                renderer.strokeColor = .systemOrange
                // The dashed renderer scales its stroke with the display density.
                renderer.lineWidth = navigationRouteLineWidth / max(displayScale, 1)
                renderer.lineDashPattern = [10, 8]
                renderer.alpha = 1
                return
            }
            guard let alternativeID = routeAlternativeID(for: overlay) else {
                renderer.strokeColor = .systemBlue
                renderer.lineWidth = navigationRouteLineWidth
                renderer.alpha = 1
                return
            }

            let isSelected = alternativeID == selectedRouteAlternativeID
            renderer.strokeColor = .systemBlue
            renderer.lineWidth = isSelected ? 8 : 5
            renderer.alpha = 1
        }
        

        
        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let place = annotation as? OnlinePOIAnnotation {
                let identifier = "OnlinePOI"
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                    as? MKMarkerAnnotationView ?? MKMarkerAnnotationView(annotation: place, reuseIdentifier: identifier)
                view.annotation = place
                view.canShowCallout = true
                view.markerTintColor = .systemOrange
                view.glyphImage = UIImage(systemName: "mappin")
                view.accessibilityLabel = place.item.name ?? String(localized: "Nearby place")
                return view
            }
            if let rider = annotation as? SocialRiderAnnotation {
                return socialLayer.annotationView(rider, map: mapView)
            }
            if let stop = annotation as? RouteCreationStopAnnotation {
                return RouteCreationMapLayer.annotationView(for: stop, on: mapView)
            }
            if let label = annotation as? BicinoContourLabelAnnotation { return BicinoContourLabelAnnotation.view(on: mapView, annotation: label) }
            // Use default view for user location
            if annotation is MKUserLocation {
                return nil
            }

            // Mark the endpoint of a saved route with the native checkered-flag
            // SF Symbol when available, falling back to the standard flag.
            if let _ = annotation as? SavedRouteFinishAnnotation {
                let identifier = "SavedRouteFinish"
                var annotationView = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView

                if annotationView == nil {
                    annotationView = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                    annotationView?.canShowCallout = false
                    annotationView?.markerTintColor = .systemGreen
                    annotationView?.glyphImage = UIImage(systemName: "flag.checkered")
                        ?? UIImage(systemName: "flag.fill")
                    annotationView?.displayPriority = .required
                    annotationView?.accessibilityLabel = String(localized: "Route finish")
                } else {
                    annotationView?.annotation = annotation
                }
                return annotationView
            }
            
            // Handle simulated position annotation
            if let _ = annotation as? SimulatedPositionAnnotation {
                let identifier = "SimulatedPositionPin"
                var annotationView = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView
                
                if annotationView == nil {
                    annotationView = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                    annotationView?.canShowCallout = true
                    annotationView?.markerTintColor = .red
                    annotationView?.glyphImage = UIImage(systemName: "bicycle")
                } else {
                    annotationView?.annotation = annotation
                }
                return annotationView
            }
            
            // Handle destination annotation
            if let destinationAnnotation = annotation as? DestinationAnnotation {
                let identifier = "DestinationPin"
                var annotationView = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView
                
                if annotationView == nil {
                    annotationView = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                    annotationView?.canShowCallout = true
                    
                    // Add a button to the callout
                    let button = UIButton(type: .detailDisclosure)
                    button.setImage(UIImage(systemName: "arrow.triangle.turn.up.right.diamond.fill"), for: .normal)
                    annotationView?.rightCalloutAccessoryView = button
                    
                    // Customize marker appearance
                    annotationView?.markerTintColor = .systemBlue
                    annotationView?.glyphImage = UIImage(systemName: "mappin.circle.fill")
                } else {
                    annotationView?.annotation = annotation
                }

                let addressLabel = DestinationCalloutLabel.make(address: destinationAnnotation.calloutAddress)
                annotationView?.detailCalloutAccessoryView = addressLabel
                
                return annotationView
            }
            
            return nil
        }
        
        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, calloutAccessoryControlTapped control: UIControl) {
            if let annotation = view.annotation,
               let stopID = routeCreationLayer.stopID(for: annotation) {
                mapView.deselectAnnotation(annotation, animated: true)
                onRouteCreationStopRemoval?(stopID)
                return
            }
            // Handle the callout button tap
            if let destinationAnnotation = view.annotation as? DestinationAnnotation,
               let destination = destinationAnnotation.destination {
                reverseGeocodingTask?.cancel()
                reverseGeocodingTask = nil

                // Pass the map's user location as fallback
                onDestinationSelected?(destination, mapView.userLocation.location)
                
                // Remove the annotation after selection
                mapView.removeAnnotation(destinationAnnotation)
            }
        }
    }
}
