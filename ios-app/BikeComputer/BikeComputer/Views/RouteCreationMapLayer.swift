import MapKit
import UIKit

/// Create a Route as the main map draws it: stop pins in MapKit's display
/// space and the planned route, converted once per plan. Render input only;
/// the map never edits stops or requests directions.
struct MapRouteCreation: Equatable {
    struct Stop: Equatable {
        enum Kind: Equatable {
            case start
            case stop(Int)
            case destination

            var title: String {
                switch self {
                case .start: String(localized: "Start")
                case .stop(let number): String(localized: "Stop \(number)")
                case .destination: String(localized: "Destination")
                }
            }
        }

        let id: UUID
        let coordinate: CLLocationCoordinate2D
        let label: String
        let kind: Kind

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.label == rhs.label && lhs.kind == rhs.kind &&
                lhs.coordinate.latitude == rhs.coordinate.latitude &&
                lhs.coordinate.longitude == rhs.coordinate.longitude
        }
    }

    /// A leg's route that is not selected, drawn lighter; tapping it selects it.
    struct Alternative: Equatable {
        let routeID: UUID
        let polyline: MKPolyline

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.routeID == rhs.routeID && lhs.polyline === rhs.polyline
        }
    }

    /// A part of the selected route the rider walks or crosses by ferry,
    /// marked along the route line.
    typealias Stretch = MapRouteStretch

    let stops: [Stop]
    /// The planned route's identity; nil while no plan is ready.
    let routeID: UUID?
    let polyline: MKPolyline?
    var alternatives: [Alternative] = []
    var stretches: [Stretch] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.stops == rhs.stops && lhs.routeID == rhs.routeID && lhs.polyline === rhs.polyline &&
            lhs.alternatives == rhs.alternatives && lhs.stretches == rhs.stretches
    }
}

final class RouteCreationStopAnnotation: NSObject, MKAnnotation {
    let stopID: UUID
    let kind: MapRouteCreation.Stop.Kind
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let subtitle: String?

    init(_ stop: MapRouteCreation.Stop) {
        stopID = stop.id
        kind = stop.kind
        coordinate = stop.coordinate
        title = stop.kind.title
        subtitle = stop.label
    }

    fileprivate func matches(_ stop: MapRouteCreation.Stop) -> Bool {
        stopID == stop.id && kind == stop.kind && subtitle == stop.label &&
            coordinate.latitude == stop.coordinate.latitude &&
            coordinate.longitude == stop.coordinate.longitude
    }
}

/// Owns the Create a Route annotations and overlay on the shared main map.
/// It never removes another layer's content.
final class RouteCreationMapLayer {
    static let markerIdentifier = "RouteCreationStop"

    private(set) var displayed: MapRouteCreation?
    private(set) var polyline: MKPolyline?
    private var alternativePolylines: [MKPolyline] = []
    private var stretches: [MapRouteCreation.Stretch] = []
    private var annotations: [RouteCreationStopAnnotation] = []
    private var fittedRouteID: UUID?
    /// A stop or route changed while the panel's layout was unsettled.
    private var pendingCameraCheck = false
    /// Below this, a fit would squeeze the route into a sliver of map.
    private let minimumVisibleSide: CGFloat = 160

    var isActive: Bool { displayed != nil }

    func owns(_ overlay: MKOverlay) -> Bool {
        guard let polyline else { return false }
        return overlay === polyline
    }

    func ownsAlternative(_ overlay: MKOverlay) -> Bool {
        alternativePolylines.contains { $0 === overlay }
    }

    /// The kind of walked or ferry stretch this overlay marks, if it is one.
    func stretchKind(of overlay: MKOverlay) -> MapRouteStretch.Kind? {
        stretches.first { $0.polyline === overlay }?.kind
    }

    /// The alternative whose line is nearest a tap, or nil when the tap is
    /// nearer the selected route or misses every line.
    func alternativeRouteID(at point: CGPoint, on mapView: MKMapView) -> UUID? {
        guard let creation = displayed, !creation.alternatives.isEmpty else { return nil }
        var candidates = creation.alternatives.map {
            MapRouteSelectionCandidate(id: $0.routeID, points: Self.screenPoints(for: $0.polyline, on: mapView))
        }
        if let routeID = creation.routeID, let polyline = creation.polyline {
            candidates.append(MapRouteSelectionCandidate(
                id: routeID,
                points: Self.screenPoints(for: polyline, on: mapView)
            ))
        }
        let nearest = MapRouteSelectionPolicy.routeID(
            nearestTo: point,
            candidates: candidates,
            preferredRouteID: creation.routeID
        )
        return nearest == creation.routeID ? nil : nearest
    }

    /// Returns true when this call removed the layer's content.
    @discardableResult
    func update(
        _ creation: MapRouteCreation?,
        on mapView: MKMapView,
        bottomPadding: CGFloat?,
        leadingPadding: CGFloat = 0
    ) -> Bool {
        guard let creation else { return clear(from: mapView) }
        let previous = displayed
        displayed = creation
        if mapView.userTrackingMode != .none {
            mapView.setUserTrackingMode(.none, animated: false)
        }

        let stopsChanged = previous?.stops != creation.stops
        if stopsChanged {
            updateAnnotations(creation.stops, on: mapView)
        }
        let routeLineChanged = polyline !== creation.polyline
        if routeLineChanged {
            if let polyline { mapView.removeOverlay(polyline) }
            polyline = creation.polyline
            if let polyline = creation.polyline {
                mapView.addOverlay(polyline, level: .aboveRoads)
            }
        }
        // The marks lie on the route line, so they go back above a new one.
        if routeLineChanged || creation.stretches != stretches {
            mapView.removeOverlays(stretches.map(\.polyline))
            stretches = creation.stretches
            mapView.addOverlays(stretches.map(\.polyline), level: .aboveRoads)
        }
        let alternatives = creation.alternatives.map(\.polyline)
        if !alternatives.elementsEqual(alternativePolylines, by: ===) {
            mapView.removeOverlays(alternativePolylines)
            alternativePolylines = alternatives
            // Beneath the selected route, which stays on top where they share roads.
            for alternative in alternatives {
                if let polyline {
                    mapView.insertOverlay(alternative, below: polyline)
                } else {
                    mapView.addOverlay(alternative, level: .aboveRoads)
                }
            }
        }

        let routeChanged = creation.routeID != nil && creation.routeID != fittedRouteID
        if routeChanged { fittedRouteID = creation.routeID }
        if stopsChanged || routeChanged { pendingCameraCheck = true }
        // A nil padding means the panel is searching or not laid out yet; a
        // tiny visible area means the keyboard is still leaving. Wait for both.
        guard pendingCameraCheck,
              let padding = edgePadding(
                  on: mapView, bottomPadding: bottomPadding, leadingPadding: leadingPadding) else { return false }
        pendingCameraCheck = false
        // The camera moves only to bring a stop or the new route into view,
        // so pans, zooms and pins dropped on screen stay where the rider put them.
        if !isVisible(creation, on: mapView, padding: padding) {
            fit(creation, on: mapView, padding: padding)
        }
        return false
    }

    @discardableResult
    func clear(from mapView: MKMapView) -> Bool {
        let hadContent = displayed != nil || polyline != nil || !annotations.isEmpty
        if let polyline { mapView.removeOverlay(polyline) }
        mapView.removeOverlays(alternativePolylines)
        mapView.removeOverlays(stretches.map(\.polyline))
        mapView.removeAnnotations(annotations)
        polyline = nil
        alternativePolylines = []
        stretches = []
        annotations = []
        displayed = nil
        fittedRouteID = nil
        pendingCameraCheck = false
        return hadContent
    }

    func stopID(for annotation: MKAnnotation) -> UUID? {
        (annotation as? RouteCreationStopAnnotation)?.stopID
    }

    static func annotationView(
        for stop: RouteCreationStopAnnotation,
        on mapView: MKMapView
    ) -> MKAnnotationView {
        let view = mapView.dequeueReusableAnnotationView(withIdentifier: markerIdentifier)
            as? MKMarkerAnnotationView
            ?? MKMarkerAnnotationView(annotation: stop, reuseIdentifier: markerIdentifier)
        view.annotation = stop
        view.canShowCallout = true
        view.displayPriority = .required
        view.animatesWhenAdded = true
        let remove = UIButton(type: .system)
        remove.setImage(UIImage(systemName: "trash"), for: .normal)
        remove.tintColor = .systemRed
        remove.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        remove.accessibilityLabel = String(localized: "Remove \(stop.kind.title)")
        view.rightCalloutAccessoryView = remove
        switch stop.kind {
        case .start:
            view.markerTintColor = .systemGreen
            view.glyphText = nil
            view.glyphImage = UIImage(systemName: "circle.fill")
        case .stop(let number):
            view.markerTintColor = .systemOrange
            view.glyphImage = nil
            view.glyphText = "\(number)"
        case .destination:
            view.markerTintColor = .systemRed
            view.glyphText = nil
            view.glyphImage = UIImage(systemName: "flag.checkered")
        }
        view.accessibilityLabel = "\(stop.kind.title), \(stop.subtitle ?? "")"
        return view
    }

    // MARK: - Private

    private static func screenPoints(for polyline: MKPolyline, on mapView: MKMapView) -> [CGPoint] {
        guard polyline.pointCount > 0 else { return [] }
        var coordinates = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: polyline.pointCount)
        polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: polyline.pointCount))
        return coordinates.map { mapView.convert($0, toPointTo: mapView) }
    }

    private func updateAnnotations(_ stops: [MapRouteCreation.Stop], on mapView: MKMapView) {
        var kept: [RouteCreationStopAnnotation] = []
        var removed: [RouteCreationStopAnnotation] = []
        for annotation in annotations {
            if stops.contains(where: annotation.matches) {
                kept.append(annotation)
            } else {
                removed.append(annotation)
            }
        }
        mapView.removeAnnotations(removed)
        let added = stops
            .filter { stop in !kept.contains { $0.matches(stop) } }
            .map { RouteCreationStopAnnotation($0) }
        mapView.addAnnotations(added)
        annotations = kept + added
    }

    /// The map left uncovered above or beside the panel, or nil when it is
    /// unknown or too small to fit anything into.
    private func edgePadding(
        on mapView: MKMapView,
        bottomPadding: CGFloat?,
        leadingPadding: CGFloat
    ) -> UIEdgeInsets? {
        guard let bottom = bottomPadding, bottom.isFinite, bottom >= 0 else { return nil }
        // In landscape the map buttons stand inside the screen's side margin.
        let padding = UIEdgeInsets(
            top: 120, left: max(leadingPadding, 40), bottom: bottom, right: 72 + mapView.safeAreaInsets.right
        )
        let visible = mapView.bounds.inset(by: padding)
        guard visible.width >= minimumVisibleSide, visible.height >= minimumVisibleSide else { return nil }
        return padding
    }

    private func isVisible(
        _ creation: MapRouteCreation,
        on mapView: MKMapView,
        padding: UIEdgeInsets
    ) -> Bool {
        let visible = mapView.bounds.inset(by: padding)
        guard !visible.isEmpty else { return true }
        let stopsVisible = creation.stops.allSatisfy {
            visible.contains(mapView.convert($0.coordinate, toPointTo: mapView))
        }
        guard stopsVisible, let polyline = creation.polyline else { return stopsVisible }
        let bounds = polyline.boundingMapRect
        let corners = [
            MKMapPoint(x: bounds.minX, y: bounds.minY),
            MKMapPoint(x: bounds.maxX, y: bounds.maxY)
        ]
        return corners.allSatisfy {
            visible.contains(mapView.convert($0.coordinate, toPointTo: mapView))
        }
    }

    private func fit(_ creation: MapRouteCreation, on mapView: MKMapView, padding: UIEdgeInsets) {
        var rect = creation.polyline?.boundingMapRect ?? .null
        for stop in creation.stops {
            let point = MKMapPoint(stop.coordinate)
            rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 0, height: 0))
        }
        guard !rect.isNull,
              [rect.origin.x, rect.origin.y, rect.width, rect.height].allSatisfy(\.isFinite) else { return }
        let minimumSide = 600 * MKMapPointsPerMeterAtLatitude(rect.origin.coordinate.latitude)
        if rect.width < minimumSide || rect.height < minimumSide {
            rect = rect.insetBy(
                dx: -max(minimumSide - rect.width, 0) / 2,
                dy: -max(minimumSide - rect.height, 0) / 2
            )
        }
        mapView.setVisibleMapRect(rect, edgePadding: padding, animated: mapView.window != nil)
    }
}
