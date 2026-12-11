import CoreLocation
import MapKit
import QuartzCore
import UIKit

final class SocialRiderAnnotation: NSObject, MKAnnotation {
    let id: String
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var title: String?
    var rider: SocialRider
    private(set) var motion: SocialRiderMapMotion
    init(_ rider: SocialRider) {
        id = rider.id; self.rider = rider; title = rider.profile.displayName
        let position = CoordinateConverter.wgs84ToGCJ02(coordinate: rider.coordinate)
        coordinate = position
        motion = SocialRiderMapMotion(at: position)
    }

    func move(to position: CLLocationCoordinate2D, at uptime: TimeInterval, duration: TimeInterval) {
        motion.move(to: position, at: uptime, duration: duration)
        if !motion.isMoving { coordinate = motion.destination }
    }

    func advance(at uptime: TimeInterval) {
        coordinate = motion.position(at: uptime)
    }

    func finishMotion() {
        coordinate = motion.finish()
    }
}

@MainActor
final class SocialRiderBadge: UIView {
    let picture = UIImageView()
    let initials = UILabel()
    let distance = UILabel()
    let cluster = UILabel()
    private var style = SocialMapMarkerStyle()
    private var isEdge: Bool?
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        picture.clipsToBounds = true
        picture.layer.borderWidth = 2; picture.layer.borderColor = UIColor.white.cgColor
        picture.backgroundColor = .systemBlue; picture.contentMode = .scaleAspectFill
        initials.textAlignment = .center; initials.textColor = .white
        distance.textAlignment = .center
        distance.textColor = .label; distance.backgroundColor = .systemBackground
        distance.clipsToBounds = true
        distance.adjustsFontSizeToFitWidth = true; distance.minimumScaleFactor = 0.6
        cluster.backgroundColor = .systemBackground; cluster.textColor = .label
        cluster.textAlignment = .center
        cluster.clipsToBounds = true; cluster.isHidden = true
        addSubview(cluster)
        addSubview(picture); addSubview(initials); addSubview(distance); bringSubviewToFront(cluster)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    /// Edge badges reserve room for distance and grouped counts; map markers are
    /// only as large as the portrait they show.
    func configure(style: SocialMapMarkerStyle, edge: Bool) {
        let size = edge ? style.badgeSize : style.annotationSize
        guard style != self.style || edge != isEdge || frame.size != size else { return }
        self.style = style; isEdge = edge
        frame.size = size
        setNeedsLayout()
        layoutIfNeeded()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let diameter = style.pictureDiameter
        picture.frame = CGRect(x: (bounds.width-diameter)/2, y: 2, width: diameter, height: diameter)
        picture.layer.cornerRadius = diameter/2
        initials.frame = picture.frame
        initials.font = .boldSystemFont(ofSize: style.initialsFontSize)
        distance.frame = CGRect(x: (bounds.width-style.distanceWidth)/2, y: diameter+2,
                                width: style.distanceWidth, height: style.numberHeight)
        distance.font = .monospacedDigitSystemFont(ofSize: style.numberFontSize, weight: .semibold)
        distance.layer.cornerRadius = style.numberHeight / 4
        cluster.frame = CGRect(x: bounds.midX+diameter/2-style.clusterWidth/2, y: 0,
                               width: style.clusterWidth, height: style.numberHeight)
        cluster.font = .boldSystemFont(ofSize: style.numberFontSize)
        cluster.layer.cornerRadius = style.numberHeight * 0.4
    }
    func update(_ rider: SocialRider, photo: UIImage?, meters: Double?, stale: Bool) {
        picture.image = photo; initials.text = photo == nil ? rider.profile.initials : nil
        distance.isHidden = meters == nil
        if let meters {
            distance.text = (stale ? "~" : "") + (meters < 1000 ? "\(Int(meters.rounded())) m" : String(format: "%.1f km", meters/1000))
        }
        alpha = stale ? 0.45 : 1
        let name = rider.profile.displayName, distanceText = distance.text ?? ""
        accessibilityLabel = stale
            ? String(localized: "\(name), \(distanceText), stale location")
            : String(localized: "\(name), \(distanceText), live location")
    }
}

@MainActor
final class SocialMapLayer {
    @MainActor
    private final class MotionDriver: NSObject {
        weak var layer: SocialMapLayer?

        init(layer: SocialMapLayer) { self.layer = layer }

        @objc func tick(_ link: CADisplayLink) {
            guard let layer else { link.invalidate(); return }
            layer.advanceMotion()
        }
    }

    private weak var map: MKMapView?
    private var riders: [String: SocialRider] = [:]
    private var photos: [String: UIImage] = [:]
    private var annotations: [String: SocialRiderAnnotation] = [:]
    private var edges: [String: SocialRiderBadge] = [:]
    private var ownLocation: CLLocation?
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var style = SocialMapMarkerStyle()

    func update(on map: MKMapView, riders: [SocialRider], photos: [String: UIImage], location: CLLocation?,
                style: SocialMapMarkerStyle = SocialMapMarkerStyle()) {
        if self.map !== map { clear() }
        self.map = map; self.photos = photos; ownLocation = location
        self.style = style
        self.riders = Dictionary(riders.prefix(25).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                Task { @MainActor in
                    guard let self, self.map != nil else { timer.invalidate(); return }
                    self.layout()
                }
            }
        }
        layout()
    }

    func clear() {
        timer?.invalidate()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
        if let map { map.removeAnnotations(Array(annotations.values)) }
        for badge in edges.values { badge.removeFromSuperview() }
        annotations.removeAll()
        edges.removeAll()
        riders.removeAll()
        photos.removeAll()
        ownLocation = nil
        map = nil
    }

    func annotationView(_ annotation: SocialRiderAnnotation, map: MKMapView) -> MKAnnotationView {
        let view = map.dequeueReusableAnnotationView(withIdentifier: "social-rider")
            ?? MKAnnotationView(annotation: annotation, reuseIdentifier: "social-rider")
        view.annotation = annotation; applyMarkerGeometry(to: view); view.canShowCallout = true
        let badge = (view.subviews.first { $0 is SocialRiderBadge } as? SocialRiderBadge)
            ?? SocialRiderBadge(frame: view.bounds)
        if badge.superview == nil { view.addSubview(badge) }
        badge.configure(style: style, edge: false)
        badge.update(annotation.rider, photo: annotation.rider.profile.avatarID.flatMap { photos[$0] },
                     meters: nil, stale: annotation.rider.age(at: Date()) >= SocialRiderMapMotion.freshAge)
        let detail = UILabel()
        detail.numberOfLines = 0
        let age = Int(annotation.rider.age(at: Date()))
        if let speed = annotation.rider.speed.map({ String(format: "%.1f", $0*3.6) }) {
            detail.text = String(localized: "Updated \(age) s ago · \(speed) km/h")
        } else {
            detail.text = String(localized: "Updated \(age) s ago")
        }
        view.detailCalloutAccessoryView = detail
        view.accessibilityLabel = badge.accessibilityLabel
        return view
    }

    private func applyMarkerGeometry(to view: MKAnnotationView) {
        if view.bounds.size != style.annotationSize { view.bounds.size = style.annotationSize }
        if view.centerOffset != style.annotationCenterOffset { view.centerOffset = style.annotationCenterOffset }
    }

    private func updateDisplayLink() {
        guard annotations.values.contains(where: { $0.motion.isMoving }) else {
            displayLink?.invalidate()
            displayLink = nil
            return
        }
        guard displayLink == nil else { return }
        let driver = MotionDriver(layer: self)
        let link = CADisplayLink(target: driver, selector: #selector(MotionDriver.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func canAnimate(on map: MKMapView) -> Bool {
        map.window != nil && !UIAccessibility.isReduceMotionEnabled
    }

    private func advanceMotion() {
        guard let map else { clear(); return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let animated = canAnimate(on: map)
        var needsLayout = false
        for annotation in annotations.values where annotation.motion.isMoving {
            if animated { annotation.advance(at: uptime) }
            let point = map.convert(annotation.coordinate, toPointTo: map)
            if !animated || !style.showsOnMap(point, in: map.bounds) {
                annotation.finishMotion()
                needsLayout = true
            }
        }
        // MapKit repositions the annotation. Recompute the badges only when
        // a moving marker hits an edge or animations are disabled.
        if needsLayout { layout() } else { updateDisplayLink() }
    }

    func layout() {
        guard let map else { return }
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let animated = canAnimate(on: map)
        let visible = riders.filter { $0.value.age(at: now) < 60 }
        for id in Array(annotations.keys) where visible[id] == nil {
            if let old = annotations.removeValue(forKey: id) { map.removeAnnotation(old) }
            edges.removeValue(forKey: id)?.removeFromSuperview()
        }
        var occupied: [(CGRect, String)] = []
        for badge in edges.values { badge.cluster.isHidden = true; badge.cluster.text = nil }
        for (id, rider) in visible.sorted(by: {
            guard let ownLocation else { return $0.key < $1.key }
            let a = ownLocation.distance(from: CLLocation(latitude: $0.value.latitude, longitude: $0.value.longitude))
            let b = ownLocation.distance(from: CLLocation(latitude: $1.value.latitude, longitude: $1.value.longitude))
            return a == b ? $0.key < $1.key : a < b
        }) {
            let annotation: SocialRiderAnnotation
            if let old = annotations[id] {
                annotation = old
                if rider.latitude != old.rider.latitude || rider.longitude != old.rider.longitude {
                    let target = CoordinateConverter.wgs84ToGCJ02(coordinate: rider.coordinate)
                    let currentPoint = map.convert(old.coordinate, toPointTo: map)
                    let targetPoint = map.convert(target, toPointTo: map)
                    let bothOnMap = style.showsOnMap(currentPoint, in: map.bounds) &&
                        style.showsOnMap(targetPoint, in: map.bounds)
                    let duration = animated && bothOnMap
                        ? SocialRiderMapMotion.duration(from: old.rider, to: rider, now: now) : 0
                    old.move(to: target, at: uptime, duration: duration)
                }
                old.rider = rider
            } else {
                annotation = SocialRiderAnnotation(rider)
                annotations[id] = annotation
                map.addAnnotation(annotation)
            }
            var point = map.convert(annotation.coordinate, toPointTo: map)
            if annotation.motion.isMoving, !animated || !style.showsOnMap(point, in: map.bounds) {
                annotation.finishMotion()
                point = map.convert(annotation.coordinate, toPointTo: map)
            }
            let onMap = style.showsOnMap(point, in: map.bounds)
            let stale = rider.age(at: now) >= SocialRiderMapMotion.freshAge
            map.view(for: annotation)?.isHidden = !onMap
            if onMap {
                edges.removeValue(forKey: id)?.removeFromSuperview()
                if let view = map.view(for: annotation), let badge = view.subviews.first(where: { $0 is SocialRiderBadge }) as? SocialRiderBadge {
                    applyMarkerGeometry(to: view)
                    badge.configure(style: style, edge: false)
                    badge.update(rider, photo: rider.profile.avatarID.flatMap { photos[$0] }, meters: nil, stale: stale)
                }
                continue
            }
            guard let ownLocation, abs(ownLocation.timestamp.timeIntervalSinceNow) < 30,
                  ownLocation.horizontalAccuracy >= 0, ownLocation.horizontalAccuracy <= 100 else {
                edges.removeValue(forKey: id)?.removeFromSuperview(); continue
            }
            let target = CLLocation(latitude: rider.latitude, longitude: rider.longitude)
            let meters = ownLocation.distance(from: target)
            guard meters >= 3 else { edges.removeValue(forKey: id)?.removeFromSuperview(); continue }
            guard let center = SocialMapGeometry.edgeCenter(projected: point, bounds: map.bounds,
                                                           badgeSize: style.badgeSize) else {
                edges.removeValue(forKey: id)?.removeFromSuperview(); continue
            }
            var origin = CGPoint(x: center.x-style.badgeSize.width/2, y: center.y-style.badgeSize.height/2)
            // Preserve bearing within a small arc; overlapping extras remain
            // available through the rider list instead of inventing a direction.
            let rect = CGRect(origin: origin, size: style.badgeSize)
            if let overlap = occupied.first(where: { $0.0.intersects(rect) }), let retained = edges[overlap.1] {
                let previous = Int(retained.cluster.text?.dropFirst() ?? "0") ?? 0
                retained.cluster.text = "+\(previous + 1)"; retained.cluster.isHidden = false
                edges.removeValue(forKey: id)?.removeFromSuperview(); continue
            }
            occupied.append((rect,id))
            origin.x = origin.x.rounded(); origin.y = origin.y.rounded()
            let badge = edges[id] ?? SocialRiderBadge(frame: CGRect(origin: origin, size: rect.size))
            badge.configure(style: style, edge: true)
            badge.frame.origin = origin
            badge.update(rider, photo: rider.profile.avatarID.flatMap { photos[$0] }, meters: meters, stale: stale)
            if badge.superview == nil { map.addSubview(badge) }
            edges[id] = badge
        }
        updateDisplayLink()
    }

    static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let p = a.latitude * .pi/180, q = b.latitude * .pi/180, d = (b.longitude-a.longitude) * .pi/180
        return atan2(sin(d)*cos(q), cos(p)*sin(q)-sin(p)*cos(q)*cos(d)) * 180 / .pi
    }
}
