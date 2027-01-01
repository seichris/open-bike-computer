import UIKit
import MapKit

// MapView only needs the selection bounds shape in this focused Catalyst test.
struct OfflineMapBounds {
    let minLon: Double
    let minLat: Double
    let maxLon: Double
    let maxLat: Double
}

@MainActor
private final class RecordingMapView: MKMapView {
    private var recordedViews: [ObjectIdentifier: MKAnnotationView] = [:]
    var annotationViewProvider: ((MKAnnotation) -> MKAnnotationView?)?
    var convertedCoordinate: CLLocationCoordinate2D?
    private(set) var selectionCount = 0
    private(set) var deselectionCount = 0
    private(set) var cameraUpdateCount = 0
    private(set) var regionUpdateCount = 0
    private(set) var fittedPaddings: [UIEdgeInsets] = []
    private var recordedSelectedAnnotations: [MKAnnotation] = []
    private var recordedUserTrackingMode: MKUserTrackingMode = .none
    var pointForCoordinate: ((CLLocationCoordinate2D) -> CGPoint)?

    override var selectedAnnotations: [MKAnnotation] {
        get { recordedSelectedAnnotations }
        set { recordedSelectedAnnotations = newValue }
    }

    override var userTrackingMode: MKUserTrackingMode {
        get { recordedUserTrackingMode }
        set { recordedUserTrackingMode = newValue }
    }

    override func setUserTrackingMode(_ mode: MKUserTrackingMode, animated: Bool) {
        recordedUserTrackingMode = mode
    }

    override func setCamera(_ camera: MKMapCamera, animated: Bool) {
        cameraUpdateCount += 1
    }

    override func setRegion(_ region: MKCoordinateRegion, animated: Bool) {
        regionUpdateCount += 1
    }

    override func setVisibleMapRect(_ mapRect: MKMapRect, edgePadding insets: UIEdgeInsets, animated: Bool) {
        fittedPaddings.append(insets)
    }

    override func view(for annotation: MKAnnotation) -> MKAnnotationView? {
        let identifier = ObjectIdentifier(annotation as AnyObject)
        if let recordedView = recordedViews[identifier] {
            return recordedView
        }

        guard let annotationView = annotationViewProvider?(annotation) else { return nil }
        recordedViews[identifier] = annotationView
        return annotationView
    }

    override func convert(_ point: CGPoint, toCoordinateFrom view: UIView?) -> CLLocationCoordinate2D {
        convertedCoordinate ?? super.convert(point, toCoordinateFrom: view)
    }

    override func convert(
        _ coordinate: CLLocationCoordinate2D,
        toPointTo view: UIView?
    ) -> CGPoint {
        pointForCoordinate?(coordinate) ??
            super.convert(coordinate, toPointTo: view)
    }

    override func selectAnnotation(_ annotation: MKAnnotation, animated: Bool) {
        selectionCount += 1
        recordedSelectedAnnotations = [annotation]
        view(for: annotation)?.setSelected(true, animated: false)
    }

    override func deselectAnnotation(_ annotation: MKAnnotation?, animated: Bool) {
        deselectionCount += 1
        if let annotation {
            recordedSelectedAnnotations.removeAll { $0 === annotation }
            view(for: annotation)?.setSelected(false, animated: false)
        }
    }
}

@MainActor
private final class RecordingLongPressGestureRecognizer: UILongPressGestureRecognizer {
    private var recordedState: UIGestureRecognizer.State
    private let recordedLocation: CGPoint

    init(state: UIGestureRecognizer.State, location: CGPoint) {
        recordedState = state
        recordedLocation = location
        super.init(target: nil, action: nil)
    }

    override var state: UIGestureRecognizer.State {
        get { recordedState }
        set { recordedState = newValue }
    }

    override func location(in view: UIView?) -> CGPoint {
        recordedLocation
    }
}

private final class RecordingRoute: MKRoute {}

@MainActor
private final class RecordingTapGestureRecognizer: UITapGestureRecognizer {
    private var recordedState: UIGestureRecognizer.State
    private let recordedLocation: CGPoint

    init(state: UIGestureRecognizer.State, location: CGPoint) {
        recordedState = state
        recordedLocation = location
        super.init(target: nil, action: nil)
    }

    override var state: UIGestureRecognizer.State {
        get { recordedState }
        set { recordedState = newValue }
    }

    override func location(in view: UIView?) -> CGPoint {
        recordedLocation
    }
}

private final class RecordingPolylineRoute: MKRoute {
    private let storedPolyline: MKPolyline

    init(coordinates: [CLLocationCoordinate2D]) {
        storedPolyline = MKPolyline(
            coordinates: coordinates,
            count: coordinates.count
        )
        super.init()
    }

    override var polyline: MKPolyline {
        storedPolyline
    }
}

@main
struct DestinationCalloutLayoutTests {
    @MainActor
    static func main() async {
        await testOnlinePOIReadOnlySelection()
        testLabelExpansion()
        testInitialGPSFollow()
        testRouteAlternativeMapSelection()
        await testDestinationSelectionTrackingIntegration()
        await testResolvedAddressCallbackAndRecentInsertion()
        await testFallbackAddress()
        await testStaleResolutionCancellation()
        await testRouteCreationLongPressAndStopPins()
        testRouteCreationFitsBesideLandscapePanel()

        print("DestinationCalloutLayoutTests passed")
    }

    /// While a route is being created, touch and hold adds a stop instead of
    /// a Navigate Here pin, and the map draws only the creator's own pins.
    @MainActor
    private static func testRouteCreationLongPressAndStopPins() async {
        let office = CLLocationCoordinate2D(latitude: 51.5040, longitude: -0.1000)
        let mapView = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator(addressResolver: { _ in nil })
        coordinator.mapView = mapView
        mapView.convertedCoordinate = office
        mapView.userTrackingMode = .follow
        var destinationSelections = 0
        var longPresses: [CLLocationCoordinate2D] = []
        var removals: [UUID] = []
        coordinator.onDestinationSelected = { _, _ in destinationSelections += 1 }
        coordinator.onRouteCreationLongPress = { longPresses.append($0) }
        coordinator.onRouteCreationStopRemoval = { removals.append($0) }

        coordinator.handleLongPress(RecordingLongPressGestureRecognizer(
            state: .began, location: CGPoint(x: 195, y: 422)
        ))
        coordinator.handleLongPress(RecordingLongPressGestureRecognizer(
            state: .changed, location: CGPoint(x: 195, y: 422)
        ))
        precondition(
            longPresses.count == 1 && longPresses[0].latitude == office.latitude &&
                longPresses[0].longitude == office.longitude,
            "while creating a route, touch and hold reports its map coordinate once"
        )
        precondition(
            !mapView.annotations.contains { $0 is DestinationAnnotation } && destinationSelections == 0,
            "while creating a route, touch and hold drops no Navigate Here pin"
        )

        let startID = UUID()
        let stopID = UUID()
        let destinationID = UUID()
        let start = CLLocationCoordinate2D(latitude: 51.5000, longitude: -0.1000)
        let bakery = CLLocationCoordinate2D(latitude: 51.5020, longitude: -0.0980)
        let polyline = MKPolyline(coordinates: [start, bakery, office], count: 3)
        let creation = MapRouteCreation(
            stops: [
                .init(id: startID, coordinate: start, label: "Current Location", kind: .start),
                .init(id: stopID, coordinate: bakery, label: "Bakery", kind: .stop(1)),
                .init(id: destinationID, coordinate: office, label: "Office", kind: .destination)
            ],
            routeID: UUID(),
            polyline: polyline
        )
        coordinator.routeCreationLayer.update(creation, on: mapView, bottomPadding: 300)
        let pins = mapView.annotations.compactMap { $0 as? RouteCreationStopAnnotation }
        precondition(
            pins.count == 3 && mapView.userTrackingMode == .none &&
                coordinator.isFreePanActive(mapView: mapView, isOfflineMapSelectionActive: false) &&
                mapView.overlays.contains { $0 === polyline },
            "a route being created shows its stops and route and stops following the rider"
        )
        let renderer = coordinator.mapView(mapView, rendererFor: polyline) as? MKPolylineRenderer
        precondition(
            renderer?.strokeColor == .systemBlue && renderer?.lineWidth == 6 && renderer?.lineDashPattern == nil,
            "the planned route is drawn as a solid route line"
        )
        guard let stopPin = pins.first(where: { $0.stopID == stopID }),
              let stopView = coordinator.mapView(mapView, viewFor: stopPin) as? MKMarkerAnnotationView,
              let remove = stopView.rightCalloutAccessoryView as? UIControl,
              let destinationPin = pins.first(where: { $0.stopID == destinationID }),
              let destinationView = coordinator.mapView(mapView, viewFor: destinationPin) as? MKMarkerAnnotationView else {
            preconditionFailure("route creation pins should have marker views with a remove button")
        }
        precondition(
            stopPin.title == "Stop 1" && stopPin.subtitle == "Bakery" && stopView.glyphText == "1" &&
                stopView.markerTintColor == .systemOrange && destinationView.markerTintColor == .systemRed &&
                destinationView.glyphImage != nil,
            "pins show their role, number and place"
        )
        coordinator.mapView(mapView, annotationView: stopView, calloutAccessoryControlTapped: remove)
        precondition(removals == [stopID], "a pin's remove button asks to remove that stop")

        let keptStart = pins.first { $0.stopID == startID }
        let renamed = MapRouteCreation(
            stops: [
                creation.stops[0],
                creation.stops[1],
                .init(id: destinationID, coordinate: office, label: "Office HQ", kind: .destination)
            ],
            routeID: creation.routeID,
            polyline: polyline
        )
        coordinator.routeCreationLayer.update(renamed, on: mapView, bottomPadding: 300)
        let renamedPins = mapView.annotations.compactMap { $0 as? RouteCreationStopAnnotation }
        precondition(
            renamedPins.count == 3 && renamedPins.contains { $0 === keptStart } &&
                renamedPins.contains { $0.subtitle == "Office HQ" } &&
                !renamedPins.contains { $0.subtitle == "Office" },
            "a renamed stop replaces only its own pin"
        )

        let other = MKPointAnnotation()
        mapView.addAnnotation(other)
        precondition(
            coordinator.routeCreationLayer.update(nil, on: mapView, bottomPadding: nil) &&
                !mapView.annotations.contains { $0 is RouteCreationStopAnnotation } &&
                !mapView.overlays.contains { $0 === polyline } &&
                mapView.annotations.contains { $0 === other } &&
                !coordinator.routeCreationLayer.isActive,
            "ending route creation removes only its own pins and route"
        )

        coordinator.onRouteCreationLongPress = nil
        coordinator.handleLongPress(RecordingLongPressGestureRecognizer(
            state: .began, location: CGPoint(x: 195, y: 422)
        ))
        precondition(
            mapView.annotations.contains { $0 is DestinationAnnotation },
            "outside route creation, touch and hold drops a Navigate Here pin as before"
        )
        await coordinator.waitForReverseGeocodingForTesting()
    }

    /// In landscape the Create a Route panel covers the map's left side, so a
    /// stop behind it is out of sight and the map brings it out.
    @MainActor
    private static func testRouteCreationFitsBesideLandscapePanel() {
        let map = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 667, height: 375))
        let layer = MapViewContainer.Coordinator(addressResolver: { _ in nil }).routeCreationLayer
        func creation(_ latitude: Double) -> MapRouteCreation {
            MapRouteCreation(
                stops: [.init(id: UUID(), coordinate: .init(latitude: latitude, longitude: -0.1),
                              label: "Office", kind: .destination)],
                routeID: nil,
                polyline: nil
            )
        }
        map.pointForCoordinate = { _ in CGPoint(x: 480, y: 200) }
        layer.update(creation(51.50), on: map, bottomPadding: 24, leadingPadding: 384)
        precondition(map.fittedPaddings.isEmpty, "a stop beside the landscape panel leaves the map where it is")
        map.pointForCoordinate = { _ in CGPoint(x: 200, y: 200) }
        layer.update(creation(51.51), on: map, bottomPadding: 24, leadingPadding: 384)
        precondition(
            map.fittedPaddings == [UIEdgeInsets(top: 120, left: 384, bottom: 24, right: 72)],
            "a stop behind the landscape panel is brought into the map beside it"
        )
        layer.update(creation(51.52), on: map, bottomPadding: 24)
        precondition(map.fittedPaddings.count == 1, "without a panel at the side the same stop is in sight")
    }

    @MainActor
    private static func testInitialGPSFollow() {
        let map = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator()
        coordinator.isUserLocationAuthorized = true
        let firstFix = CLLocation(latitude: 1.3, longitude: 103.85)
        coordinator.updateInitialRegionIfNeeded(mapView: map, location: nil,
            simulatedPosition: nil, isSimulationMode: false, isFreePanActive: false)
        precondition(!coordinator.hasSetInitialRegion,
                     "startup waits for an actual location before establishing its camera")
        coordinator.updateInitialRegionIfNeeded(mapView: map, location: firstFix,
            simulatedPosition: nil, isSimulationMode: false, isFreePanActive: false)
        precondition(coordinator.hasSetInitialRegion && map.userTrackingMode == .follow,
                     "the first GPS fix enables native follow and its active tracking button")
        let regionCount = map.regionUpdateCount
        map.userTrackingMode = .none
        coordinator.updateInitialRegionIfNeeded(mapView: map,
            location: CLLocation(latitude: 1.31, longitude: 103.86),
            simulatedPosition: nil, isSimulationMode: false, isFreePanActive: false)
        precondition(map.regionUpdateCount == regionCount && map.userTrackingMode == .none,
                     "later GPS fixes preserve a rider's manual pan")
        let selection = MapViewContainer.Coordinator()
        selection.isUserLocationAuthorized = true
        selection.updateInitialRegionIfNeeded(mapView: map, location: firstFix,
            simulatedPosition: nil, isSimulationMode: false, isFreePanActive: true)
        precondition(!selection.hasSetInitialRegion && map.userTrackingMode == .none,
                     "a first fix does not steal the camera from map selection")
    }

    @MainActor
    private static func testOnlinePOIReadOnlySelection() async {
        let item = MKMapItem(placemark: MKPlacemark(coordinate:
            CLLocationCoordinate2D(latitude: 1.3, longitude: 103.85)))
        item.name = "Fixture cafe"
        let map = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator()
        coordinator.isUserLocationAuthorized = true
        map.userTrackingMode = .follow
        coordinator.isOnlinePOISearchActive = true
        var selected: MKMapItem?
        var navigationCallbacks = 0
        coordinator.onOnlinePOISelected = { selected = $0 }
        coordinator.onDestinationSelected = { _, _ in navigationCallbacks += 1 }
        coordinator.updateOnlinePOIs([item], selected: nil, on: map, bottomPadding: 280)
        let annotation = map.annotations.compactMap { $0 as? OnlinePOIAnnotation }.first!
        let view = coordinator.mapView(map, viewFor: annotation)!
        precondition(view.rightCalloutAccessoryView == nil && view.leftCalloutAccessoryView == nil,
                     "Online pins have no route/favorite accessory action")
        coordinator.mapView(map, didSelect: view)
        coordinator.mapView(map, annotationView: view,
                            calloutAccessoryControlTapped: UIControl())
        precondition(selected === item && navigationCallbacks == 0,
                     "Selecting an online pin cannot enter the destination callback")
        precondition(coordinator.isFreePanActive(mapView: map, isOfflineMapSelectionActive: false),
                     "Search stays on the chosen map area instead of following GPS")
        precondition(map.userTrackingMode == .none)
        coordinator.updateOnlinePOIs([item], selected: item, on: map, bottomPadding: 280)
        let originalSelections = map.selectionCount
        map.deselectAnnotation(annotation, animated: false)
        coordinator.mapView(map, didDeselect: view)
        try? await Task.sleep(nanoseconds: 20_000_000)
        precondition(selected == nil, "Map deselection must clear the detail card's selection")
        coordinator.updateOnlinePOIs([item], selected: item, on: map, bottomPadding: 280)
        precondition(map.selectionCount == originalSelections + 1,
                     "The same result can be selected and focused again after map deselection")
        // A transient deselect/reselect must not erase the selected result.
        selected = item
        map.deselectAnnotation(annotation, animated: false)
        coordinator.mapView(map, didDeselect: view)
        map.selectAnnotation(annotation, animated: false)
        try? await Task.sleep(nanoseconds: 20_000_000)
        precondition(selected === item, "A synchronous map reselect keeps the current detail card")
        coordinator.isOnlinePOISearchActive = false
        coordinator.updateOnlinePOIs([], selected: nil, on: map, bottomPadding: 280)
        precondition(!map.annotations.contains { $0 is OnlinePOIAnnotation },
                     "Clearing search removes all online map annotations")
        precondition(map.userTrackingMode == .follow,
                     "Closing Nearby must resume rider tracking")
        coordinator.isNavigating = true
        coordinator.isOnlinePOISearchActive = true
        coordinator.updateOnlinePOIs([], selected: nil, on: map, bottomPadding: 280)
        coordinator.isOnlinePOISearchActive = false
        coordinator.updateOnlinePOIs([], selected: nil, on: map, bottomPadding: 280)
        precondition(map.userTrackingMode == .followWithHeading,
                     "Ending Nearby restores the navigation tracking policy")
        coordinator.isOnlinePOISearchActive = true
        coordinator.updateOnlinePOIs([], selected: nil, on: map, bottomPadding: 280)
        coordinator.offlineMapSelectionFrame = CGRect(x: 0, y: 0, width: 100, height: 100)
        coordinator.isOnlinePOISearchActive = false
        coordinator.updateOnlinePOIs([], selected: nil, on: map, bottomPadding: 280)
        precondition(map.userTrackingMode == .none,
                     "Ending Nearby cannot interrupt another free-pan mode")
        coordinator.offlineMapSelectionFrame = nil
        coordinator.isOnlinePOISearchActive = true
        coordinator.updateOnlinePOIs([], selected: nil, on: map, bottomPadding: 280)
        coordinator.isOnlinePOISearchActive = false
        coordinator.isSimulationMode = true
        coordinator.simulatedPosition = item.placemark.coordinate
        let previousCameraUpdates = map.cameraUpdateCount
        coordinator.updateOnlinePOIs([], selected: nil, on: map, bottomPadding: 280)
        precondition(map.cameraUpdateCount == previousCameraUpdates + 1,
                     "Ending Nearby restores the simulated rider camera")
    }

    @MainActor
    private static func testRouteAlternativeMapSelection() {
        let sharedStart = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let sharedFinish = CLLocationCoordinate2D(latitude: 0, longitude: 2)
        let directRoute = RecordingPolylineRoute(
            coordinates: [sharedStart, sharedFinish]
        )
        let scenicRoute = RecordingPolylineRoute(
            coordinates: [
                sharedStart,
                CLLocationCoordinate2D(latitude: 1, longitude: 1),
                sharedFinish,
            ]
        )
        let directID = UUID()
        let scenicID = UUID()
        let alternatives = [
            MapRouteAlternative(id: scenicID, route: scenicRoute),
            MapRouteAlternative(id: directID, route: directRoute),
        ]
        let mapView = RecordingMapView(
            frame: CGRect(x: 0, y: 0, width: 240, height: 240)
        )
        mapView.pointForCoordinate = {
            CGPoint(x: $0.longitude * 100, y: $0.latitude * 100)
        }
        let coordinator = MapViewContainer.Coordinator()
        coordinator.mapView = mapView
        coordinator.installRouteOverlays(
            route: nil,
            alternatives: alternatives,
            selectedAlternativeID: nil,
            on: mapView
        )
        precondition(
            mapView.overlays.count == 2,
            "route planning should render every MapKit alternative"
        )

        var selectedRouteID: UUID?
        var mapTapCount = 0
        coordinator.onRouteAlternativeSelected = {
            selectedRouteID = $0
        }
        coordinator.onMapTapped = {
            mapTapCount += 1
        }
        coordinator.handleTap(
            RecordingTapGestureRecognizer(
                state: .ended,
                location: CGPoint(x: 100, y: 96)
            )
        )
        precondition(
            selectedRouteID == scenicID,
            "tapping a divergent route segment should select its alternative"
        )
        precondition(
            mapTapCount == 1,
            "route selection should preserve the general map-tap callback"
        )

        coordinator.updateSelectedRouteAlternative(scenicID, on: mapView)
        guard let topOverlay = mapView.overlays.last as? MKPolyline else {
            preconditionFailure("the selected route should remain a polyline")
        }
        precondition(
            topOverlay === scenicRoute.polyline,
            "the selected route should render above the other alternatives"
        )

        guard let selectedRenderer = coordinator.mapView(
            mapView,
            rendererFor: scenicRoute.polyline
        ) as? MKPolylineRenderer,
              let unselectedRenderer = coordinator.mapView(
                mapView,
                rendererFor: directRoute.polyline
              ) as? MKPolylineRenderer else {
            preconditionFailure("route alternatives should use polyline renderers")
        }
        precondition(
            selectedRenderer.strokeColor == .systemBlue &&
                selectedRenderer.lineWidth == 8 &&
                selectedRenderer.alpha == 1,
            "the selected route should be prominent and blue"
        )
        precondition(
            unselectedRenderer.strokeColor == .systemBlue &&
                unselectedRenderer.lineWidth == 5 &&
                unselectedRenderer.alpha == 1,
            "unselected routes should remain blue and use a narrower line"
        )

        selectedRouteID = nil
        coordinator.handleTap(
            RecordingTapGestureRecognizer(
                state: .ended,
                location: CGPoint(x: 100, y: 4)
            )
        )
        precondition(
            selectedRouteID == directID,
            "tapping the direct route should switch away from the scenic route"
        )
        coordinator.updateSelectedRouteAlternative(directID, on: mapView)

        selectedRouteID = nil
        coordinator.handleTap(
            RecordingTapGestureRecognizer(
                state: .ended,
                location: CGPoint(x: 0, y: 0)
            )
        )
        precondition(
            selectedRouteID == directID,
            "tapping a shared segment should preserve the selected route"
        )

        selectedRouteID = nil
        coordinator.handleTap(
            RecordingTapGestureRecognizer(
                state: .ended,
                location: CGPoint(x: 100, y: 200)
            )
        )
        precondition(
            selectedRouteID == nil,
            "a tap outside the route tolerance should not change selection"
        )
    }

    @MainActor
    private static func testDestinationSelectionTrackingIntegration() async {
        let coordinate = CLLocationCoordinate2D(latitude: 1.35210, longitude: 103.81980)
        let mapView = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator(addressResolver: { _ in nil })
        coordinator.mapView = mapView
        coordinator.isUserLocationAuthorized = true
        mapView.convertedCoordinate = coordinate
        mapView.annotationViewProvider = { annotation in
            coordinator.mapView(mapView, viewFor: annotation)
        }
        coordinator.onDestinationSelected = { _, _ in }
        mapView.userTrackingMode = .follow

        let longPress = RecordingLongPressGestureRecognizer(
            state: .began,
            location: CGPoint(x: 100, y: 100)
        )
        coordinator.handleLongPress(longPress)

        guard let annotation = mapView.selectedAnnotations.first as? DestinationAnnotation else {
            preconditionFailure("a newly dropped destination should be selected")
        }
        precondition(
            mapView.userTrackingMode == .none,
            "long-press destination selection should disable tracking"
        )

        coordinator.updateUserTrackingMode(
            mapView: mapView,
            isNavigating: false,
            isOfflineMapSelectionActive: false,
            animated: false
        )
        precondition(
            mapView.userTrackingMode == .none,
            "a selected destination callout should preserve free panning"
        )

        let destinationFreePanActive = coordinator.isFreePanActive(
            mapView: mapView,
            isOfflineMapSelectionActive: false
        )
        let cameraUpdatesBeforeDestinationRoute = mapView.cameraUpdateCount
        let destinationRouteCoordinate = CLLocationCoordinate2D(latitude: 1.3525, longitude: 103.8202)
        coordinator.configureRouteCamera(
            mapView: mapView,
            route: RecordingRoute(),
            location: nil,
            simulatedPosition: destinationRouteCoordinate,
            isSimulationMode: true,
            isNavigating: true,
            isFreePanActive: destinationFreePanActive
        )
        coordinator.updateSimulatedNavigationCamera(
            mapView: mapView,
            coordinate: destinationRouteCoordinate,
            isFreePanActive: destinationFreePanActive,
            animated: false
        )
        precondition(
            destinationFreePanActive &&
                mapView.cameraUpdateCount == cameraUpdatesBeforeDestinationRoute,
            "route start and simulation ticks should preserve a selected destination callout"
        )

        guard let annotationView = mapView.view(for: annotation) else {
            preconditionFailure("the selected destination should have an annotation view")
        }
        coordinator.mapView(mapView, didDeselect: annotationView)
        await waitForMainQueue()
        precondition(
            mapView.userTrackingMode == .none,
            "a temporary callout refresh must not resume tracking after the pin is reselected"
        )

        mapView.deselectAnnotation(annotation, animated: false)
        coordinator.mapView(mapView, didDeselect: annotationView)
        await waitForMainQueue()

        precondition(
            !mapView.selectedAnnotations.contains { $0 is DestinationAnnotation },
            "dismissing the callout should end destination selection"
        )
        precondition(
            mapView.userTrackingMode == .follow,
            "the MapKit deselection callback should resume dot-mode follow"
        )

        coordinator.isNavigating = true
        mapView.userTrackingMode = .none
        coordinator.mapView(mapView, didDeselect: annotationView)
        await waitForMainQueue()
        precondition(
            mapView.userTrackingMode == .followWithHeading,
            "the MapKit deselection callback should resume navigation heading-follow"
        )

        coordinator.updateUserTrackingMode(
            mapView: mapView,
            isNavigating: true,
            isOfflineMapSelectionActive: true,
            animated: false
        )
        precondition(
            mapView.userTrackingMode == .none,
            "offline map selection should disable heading-follow during navigation"
        )

        let cameraUpdatesBeforeSelection = mapView.cameraUpdateCount
        let simulatedCoordinate = CLLocationCoordinate2D(latitude: 1.353, longitude: 103.82)
        coordinator.updateSimulatedNavigationCamera(
            mapView: mapView,
            coordinate: simulatedCoordinate,
            isFreePanActive: true,
            animated: false
        )
        precondition(
            mapView.cameraUpdateCount == cameraUpdatesBeforeSelection,
            "simulated navigation updates should not recenter an offline selection"
        )

        mapView.userTrackingMode = .followWithHeading
        coordinator.configureRouteCamera(
            mapView: mapView,
            route: RecordingRoute(),
            location: nil,
            simulatedPosition: simulatedCoordinate,
            isSimulationMode: false,
            isNavigating: true,
            isFreePanActive: true
        )
        precondition(
            mapView.cameraUpdateCount == cameraUpdatesBeforeSelection &&
                mapView.userTrackingMode == .none,
            "route replacement should not move a navigating offline selection"
        )

        coordinator.updateSimulatedNavigationCamera(
            mapView: mapView,
            coordinate: simulatedCoordinate,
            isFreePanActive: false,
            animated: false
        )
        precondition(
            mapView.cameraUpdateCount == cameraUpdatesBeforeSelection + 1,
            "simulated navigation camera updates should resume after selection"
        )

        coordinator.updateUserTrackingMode(
            mapView: mapView,
            isNavigating: true,
            isOfflineMapSelectionActive: false,
            animated: false
        )
        precondition(
            mapView.userTrackingMode == .followWithHeading,
            "real navigation heading-follow should resume after offline selection"
        )

        let liveLocation = CLLocation(latitude: 1.354, longitude: 103.821)
        coordinator.hasSetInitialRegion = false
        let regionUpdatesBeforeLateLocation = mapView.regionUpdateCount
        coordinator.updateInitialRegionIfNeeded(
            mapView: mapView,
            location: liveLocation,
            simulatedPosition: nil,
            isSimulationMode: false,
            isFreePanActive: true
        )
        precondition(
            mapView.regionUpdateCount == regionUpdatesBeforeLateLocation &&
                !coordinator.hasSetInitialRegion,
            "a late first location should not recenter an active free-pan selection"
        )

        coordinator.hasSetInitialRegion = true
        mapView.userTrackingMode = .followWithHeading
        coordinator.finishNavigationTracking(
            mapView: mapView,
            isUserLocationAuthorized: true,
            isFreePanActive: true
        )
        precondition(
            mapView.userTrackingMode == .none && coordinator.hasSetInitialRegion,
            "stopping navigation should preserve the selected map region"
        )

        coordinator.updateInitialRegionIfNeeded(
            mapView: mapView,
            location: liveLocation,
            simulatedPosition: nil,
            isSimulationMode: false,
            isFreePanActive: true
        )
        precondition(
            mapView.regionUpdateCount == regionUpdatesBeforeLateLocation,
            "the next GPS update should not recenter after navigation stops during selection"
        )

        coordinator.updateUserTrackingMode(
            mapView: mapView,
            isNavigating: false,
            isOfflineMapSelectionActive: false,
            animated: false
        )
        precondition(
            mapView.userTrackingMode == .follow,
            "dot-mode follow should resume when free-pan selection exits"
        )
    }

    @MainActor
    private static func waitForMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    @MainActor
    private static func testLabelExpansion() {
        let label = DestinationCalloutLabel.make(address: "Finding address…")
        let pendingSize = measuredSize(of: label)

        DestinationCalloutLabel.update(
            label,
            address: "No. 557 Lingling Road, Xuhui District, Shanghai, China"
        )
        let resolvedSize = measuredSize(of: label)

        precondition(label.numberOfLines == 0, "destination address must allow multiple lines")
        precondition(
            label.lineBreakMode == .byWordWrapping,
            "destination address must wrap at word boundaries"
        )
        precondition(
            resolvedSize.height > pendingSize.height,
            "resolved destination address must expand beyond the placeholder height"
        )
    }

    @MainActor
    private static func testResolvedAddressCallbackAndRecentInsertion() async {
        let suiteName = "DestinationCalloutLayoutTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("destination callout defaults should be available")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let address = "No. 557 Lingling Road, Xuhui District, Shanghai, China"
        let coordinate = CLLocationCoordinate2D(latitude: 31.18521, longitude: 121.44709)
        let mapView = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator(addressResolver: { _ in address })
        let store = SavedDestinationStore(defaults: defaults)
        var callbackDestination: SavedDestination?

        coordinator.mapView = mapView
        mapView.convertedCoordinate = coordinate
        mapView.annotationViewProvider = { annotation in
            coordinator.mapView(mapView, viewFor: annotation)
        }
        coordinator.onDestinationSelected = MapDestinationSelection.handler(store: store) { destination, _ in
            callbackDestination = destination
        }
        let longPress = RecordingLongPressGestureRecognizer(
            state: .began,
            location: CGPoint(x: 195, y: 422)
        )
        coordinator.handleLongPress(longPress)

        guard let annotation = mapView.annotations.compactMap({ $0 as? DestinationAnnotation }).first,
              let annotationView = mapView.view(for: annotation),
              let addressLabel = annotationView.detailCalloutAccessoryView as? UILabel,
              let navigateButton = annotationView.rightCalloutAccessoryView as? UIButton else {
            preconditionFailure("destination annotation and callout should be created")
        }
        precondition(
            navigateButton.image(for: .normal) != nil,
            "the shipped destination annotation view should expose Navigate Here"
        )
        let pendingSize = measuredSize(of: addressLabel)

        await coordinator.waitForReverseGeocodingForTesting()

        precondition(annotation.calloutAddress == address, "resolved address should update the annotation")
        precondition(annotation.destination?.name == address, "resolved address should update the route destination")
        precondition(addressLabel.text == address, "resolved address should update the visible callout label")
        precondition(
            measuredSize(of: addressLabel).height > pendingSize.height,
            "resolved callout should expand while selected"
        )
        precondition(mapView.selectionCount == 2, "visible callout should be selected again after resizing")
        precondition(mapView.deselectionCount == 1, "visible callout should be rebuilt after resizing")

        coordinator.mapView(
            mapView,
            annotationView: annotationView,
            calloutAccessoryControlTapped: navigateButton
        )

        guard let callbackDestination else {
            preconditionFailure("Navigate Here should deliver the resolved destination")
        }
        assertCoordinate(callbackDestination.coordinate, equals: coordinate, message: "callback keeps the exact pin coordinate")
        precondition(store.recentDestinations.count == 1, "Navigate Here callback should add one recent destination")
        assertCoordinate(
            store.recentDestinations[0].coordinate,
            equals: coordinate,
            message: "recent destination keeps the exact pin coordinate"
        )
        precondition(
            !mapView.annotations.contains(where: { $0 is DestinationAnnotation }),
            "selected destination annotation should be removed after navigation"
        )
    }

    @MainActor
    private static func testFallbackAddress() async {
        let coordinate = CLLocationCoordinate2D(latitude: 1.35210, longitude: 103.81980)
        let mapView = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator(addressResolver: { _ in nil })
        mapView.annotationViewProvider = { annotation in
            coordinator.mapView(mapView, viewFor: annotation)
        }
        coordinator.onDestinationSelected = { _, _ in }

        coordinator.selectDestination(at: coordinate, on: mapView)
        await coordinator.waitForReverseGeocodingForTesting()

        guard let annotation = mapView.annotations.compactMap({ $0 as? DestinationAnnotation }).first,
              let destination = annotation.destination else {
            preconditionFailure("fallback destination should remain available")
        }
        precondition(destination.name == "Dropped Pin · 1.35210, 103.81980", "failed geocoding should show coordinates")
        assertCoordinate(destination.coordinate, equals: coordinate, message: "fallback keeps the exact pin coordinate")
    }

    @MainActor
    private static func testStaleResolutionCancellation() async {
        let firstCoordinate = CLLocationCoordinate2D(latitude: 31.10000, longitude: 121.40000)
        let secondCoordinate = CLLocationCoordinate2D(latitude: 31.20000, longitude: 121.50000)
        let mapView = RecordingMapView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var firstResolverStarted = false
        var firstResolverFinished = false
        var firstResolverObservedCancellation = false
        let coordinator = MapViewContainer.Coordinator(addressResolver: { location in
            if location.coordinate.latitude == firstCoordinate.latitude {
                firstResolverStarted = true
                do {
                    try await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    firstResolverObservedCancellation = Task.isCancelled
                }
                firstResolverFinished = true
                return "Stale Address"
            }
            return "Current Address"
        })
        mapView.annotationViewProvider = { annotation in
            coordinator.mapView(mapView, viewFor: annotation)
        }
        coordinator.onDestinationSelected = { _, _ in }

        coordinator.selectDestination(at: firstCoordinate, on: mapView)
        while !firstResolverStarted {
            await Task.yield()
        }
        coordinator.selectDestination(at: secondCoordinate, on: mapView)
        await coordinator.waitForReverseGeocodingForTesting()
        while !firstResolverFinished {
            await Task.yield()
        }

        let annotations = mapView.annotations.compactMap { $0 as? DestinationAnnotation }
        precondition(firstResolverObservedCancellation, "a replaced pin should cancel its reverse-geocoding task")
        precondition(annotations.count == 1, "a newer long press should replace the previous pin")
        precondition(annotations[0].calloutAddress == "Current Address", "stale geocoding must not replace the current address")
        assertCoordinate(
            annotations[0].destination?.coordinate,
            equals: secondCoordinate,
            message: "stale geocoding must not replace the current pin"
        )
    }

    @MainActor
    private static func measuredSize(of label: UILabel) -> CGSize {
        label.systemLayoutSizeFitting(
            CGSize(
                width: DestinationCalloutLabel.preferredWidth,
                height: UIView.layoutFittingCompressedSize.height
            ),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
    }

    private static func assertCoordinate(
        _ actual: CLLocationCoordinate2D?,
        equals expected: CLLocationCoordinate2D,
        message: String
    ) {
        guard let actual else { preconditionFailure("\(message): coordinate missing") }
        precondition(abs(actual.latitude - expected.latitude) < 0.000001, "\(message): latitude differs")
        precondition(abs(actual.longitude - expected.longitude) < 0.000001, "\(message): longitude differs")
    }
}
