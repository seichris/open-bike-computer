import Combine
import Foundation
import MapKit
import SwiftUI
import UIKit

// Boundary doubles only: compile the production library, archive store,
// preview factory, and MapView coordinator in this executable.
@MainActor
final class PhoneWatchConnectivityCoordinator: ObservableObject {
    struct State {
        var isActivated = false
        var isPaired = false
        var isWatchAppInstalled = false
        var isReachable = false
        var routeSyncSchemaVersion = 2
    }
    @Published var state = State()
    var onRouteAcknowledgement: ((WatchRouteSyncMessageV1) -> Void)?
    var operations: [WatchRouteIdentityV1: WatchRouteOperationV2] = [:]
    private(set) var sideEffects = 0
    func acknowledgeCurrent(_ message: WatchRouteSyncMessageV1) {
        onRouteAcknowledgement?(WatchRouteSyncMessageV1(
            operation: message.operation, identity: message.identity, status: message.status,
            errorCode: message.errorCode, deliveryOperation: operations[message.identity]))
    }
    func transferRoute(_ record: InstalledNavigationRouteV1, deliveryOperation: WatchRouteOperationV2? = nil) -> UUID? {
        operations[WatchRouteIdentityV1(archive: record.archive)] = deliveryOperation
        sideEffects += 1
        return UUID()
    }
    func sendRouteImmediately(_ record: InstalledNavigationRouteV1, deliveryOperation: WatchRouteOperationV2? = nil) {
        sideEffects += 1
    }
    func cancelRouteTransfers(_ identity: WatchRouteIdentityV1) -> Int {
        sideEffects += 1
        return 1
    }
    func requestRouteDeletion(_ identity: WatchRouteIdentityV1, deliveryOperation: WatchRouteOperationV2? = nil) -> UUID? {
        operations[identity] = deliveryOperation
        sideEffects += 1
        return UUID()
    }
    func updateRouteDisplayNames(_ entries: [WatchRouteDisplayNameV1]) throws {
        sideEffects += 1
    }
}

struct OfflineMapBounds {
    let minLon: Double
    let minLat: Double
    let maxLon: Double
    let maxLat: Double
}

@MainActor
private final class PreviewClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

@MainActor
private final class LibraryFixture {
    let clock = PreviewClock()
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("saved-route-preview-\(UUID().uuidString)")
    let suite = "saved-route-preview.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store: NavigationRouteFileStoreV1
    let connectivity = PhoneWatchConnectivityCoordinator()
    let library: PhoneRouteLibrary

    init() {
        defaults = UserDefaults(suiteName: suite)!
        store = NavigationRouteFileStoreV1(rootDirectory: root)
        let clock = self.clock
        library = PhoneRouteLibrary(
            store: store,
            connectivity: connectivity,
            defaults: defaults,
            now: { clock.now }
        )
    }

    func install(_ archive: NavigationRouteArchiveV1) throws -> PlannedRouteSummaryV1 {
        try library.importArchive(archive.encoded(purpose: .offlineNavigation, now: clock.now))
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private final class PreviewRecordingMap: MKMapView {
    private var items: [MKOverlay] = []
    private var mode: MKUserTrackingMode = .none
    private var selection: [MKAnnotation] = []
    private var renderers: [ObjectIdentifier: MKOverlayRenderer] = [:]
    private(set) var additions = 0
    private(set) var removals = 0
    private(set) var fits: [(MKMapRect, UIEdgeInsets)] = []
    private(set) var regionUpdates = 0
    private(set) var cameraUpdates = 0
    private(set) var levels: [MKOverlayLevel] = []

    override var overlays: [MKOverlay] { items }
    override var userTrackingMode: MKUserTrackingMode {
        get { mode }
        set { mode = newValue }
    }
    override var selectedAnnotations: [MKAnnotation] {
        get { selection }
        set { selection = newValue }
    }
    override func setUserTrackingMode(_ mode: MKUserTrackingMode, animated: Bool) {
        self.mode = mode
    }
    override func addOverlay(_ overlay: MKOverlay, level: MKOverlayLevel) {
        additions += 1
        items.append(overlay)
        levels.append(level)
    }
    override func insertOverlay(_ overlay: MKOverlay, at index: Int, level: MKOverlayLevel) {
        additions += 1
        items.insert(overlay, at: index)
        levels.append(level)
    }
    override func insertOverlay(_ overlay: MKOverlay, above sibling: MKOverlay) {
        guard let index = items.firstIndex(where: { $0 === sibling }) else {
            preconditionFailure("insertOverlay(_:above:) needs a sibling on the map")
        }
        additions += 1
        items.insert(overlay, at: index + 1)
        levels.append(.aboveRoads) // The sibling's level; these tests use only aboveRoads.
    }
    override func addOverlays(_ overlays: [MKOverlay], level: MKOverlayLevel) {
        for overlay in overlays { addOverlay(overlay, level: level) }
    }
    override func removeOverlay(_ overlay: MKOverlay) {
        if items.contains(where: { $0 === overlay }) { removals += 1 }
        items.removeAll { $0 === overlay }
        renderers.removeValue(forKey: ObjectIdentifier(overlay as AnyObject))
    }
    override func removeOverlays(_ overlays: [MKOverlay]) {
        for overlay in overlays { removeOverlay(overlay) }
    }
    override func renderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        let key = ObjectIdentifier(overlay as AnyObject)
        if let renderer = renderers[key] { return renderer }
        guard let renderer = delegate?.mapView?(self, rendererFor: overlay) else { return nil }
        renderers[key] = renderer
        return renderer
    }
    override func setVisibleMapRect(_ mapRect: MKMapRect, edgePadding insets: UIEdgeInsets, animated: Bool) {
        fits.append((mapRect, insets))
    }
    override func setRegion(_ region: MKCoordinateRegion, animated: Bool) {
        regionUpdates += 1
    }

    func resetRegionUpdates() {
        regionUpdates = 0
    }
    override func setCamera(_ camera: MKMapCamera, animated: Bool) {
        cameraUpdates += 1
    }
}

private final class PreviewRecordingRoute: MKRoute {
    private let line: MKPolyline
    init(_ line: MKPolyline) {
        self.line = line
        super.init()
    }
    override var polyline: MKPolyline { line }
}

@main
@MainActor
struct SavedRouteMapPreviewTests {
    private static var checks = 0
    private static let timestamp = Date(timeIntervalSince1970: 1_800_000_000)

    static func main() async throws {
        try testLibraryReadsAndWatchIndependence()
        try testMissingReplacedAndCorruptArchives()
        try testExpiryAndDeletion()
        try testFactoryAndCoordinateBoundary()
        try testPlannedClimbOnTheCard()
        try testPlannedStretchesOnTheCardAndTheLine()
        try testOverlayOwnershipAndCamera()
        testBikeLanesOverlayOrder()
        testPausedRidePreview()
        try testSettingsAction()
        try testSavedMapKitPreview()
        try testOfflineNavigationOverlayOwnership()
        checks += try await RideMapStoreTests.run()
        print("Saved route map integration: \(checks) checks passed")
    }

    private static func check(_ condition: Bool, _ message: String) {
        precondition(condition, message)
        checks += 1
    }

    @discardableResult
    private static func failure(_ body: () throws -> Void) -> String {
        do {
            try body()
            preconditionFailure("Expected operation to fail")
        } catch {
            checks += 1
            return error.localizedDescription
        }
    }

    private static func route(
        id: UUID = UUID(), revision: UInt32 = 1,
        provider: RouteProviderMetadataV1 = RouteProviderPolicyV1.importedGPX,
        name: String = "Canal ride", points: [RouteCoordinateV1]? = nil
    ) -> NavigationRouteV1 {
        let points = points ?? [
            RouteCoordinateV1(latitude: 51.5, longitude: -0.1),
            RouteCoordinateV1(latitude: 51.501, longitude: -0.099),
            RouteCoordinateV1(latitude: 51.502, longitude: -0.098)
        ]
        return NavigationRouteV1(
            id: id, revision: revision, provider: provider,
            sourceReference: provider == RouteProviderPolicyV1.strava ?
                RouteSourceReferenceV1(providerID: provider.providerID,
                    externalRouteID: "123456", canonicalURL: "https://www.strava.com/routes/123456") : nil,
            localeIdentifier: "en_US", transportType: .cycling,
            source: RouteEndpointV1(coordinate: points[0], label: "Start"),
            destination: RouteEndpointV1(coordinate: points[points.count - 1], label: "Finish"),
            bounds: RouteBoundsV1.enclosing(points)!, distanceMeters: 300,
            expectedTravelTimeSeconds: 90, name: name, points: points,
            steps: [NavigationRouteStepV1(id: 1, geometryStartIndex: 0,
                geometryEndIndex: points.count - 1, instruction: "Continue",
                maneuver: .straight, distanceMeters: 300)],
            normalizationVersion: 1
        )
    }

    private static func archive(_ route: NavigationRouteV1, deadline: Date? = nil) throws -> NavigationRouteArchiveV1 {
        try NavigationRouteArchiveV1.create(route: route, createdAt: timestamp,
            deleteAfter: deadline, purpose: .offlineNavigation)
    }

    private static func selection(_ archive: NavigationRouteArchiveV1, name: String = "Local alias") -> SavedRouteMapSelection {
        SavedRouteMapSelection(identity: WatchRouteIdentityV1(archive: archive),
            displayName: name, route: archive.route, createdAt: archive.createdAt,
            deleteAfter: archive.deleteAfter)
    }

    /// A saved Bicino bike route shows the climb it was planned with; the
    /// figure lives beside the archive and no other route gets one.
    private static func testPlannedClimbOnTheCard() throws {
        let english = Locale(identifier: "en_US")
        let climb = RouteClimbV1(ascentMeters: 117.8, descentMeters: 38.1)
        check(climb.climbText(usesMetricSystem: true, locale: english) == "118 m climb" &&
            climb.climbText(usesMetricSystem: false, locale: english) == "386 ft climb" &&
            RouteClimbV1(ascentMeters: 1_234.4, descentMeters: 0).climbText(usesMetricSystem: true, locale: english) == "1,234 m climb" &&
            RouteClimbV1(ascentMeters: 1_234.4, descentMeters: 0).climbText(usesMetricSystem: false, locale: english) == "4,050 ft climb" &&
            RouteClimbV1.zero.climbText(usesMetricSystem: true, locale: english) == "0 m climb",
            "Climb reads in metres, or in feet for a rider who uses miles")

        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let bike = try archive(route(provider: RouteProviderPolicyV1.valhallaSavedOnPhone))
        let summary = try fixture.install(bike)
        check(try fixture.library.mapSelection(for: summary).plannedClimb == nil,
            "A Bicino route saved without a climb has none")
        let archiveFile = try fixture.store.record(matching: WatchRouteIdentityV1(archive: bike), now: fixture.clock.now).fileURL
        let archiveBytes = try Data(contentsOf: archiveFile)
        fixture.library.savePlannedClimb(climb, for: bike)
        let loaded = try fixture.library.mapSelection(for: summary)
        let archiveBytesAfter = try Data(contentsOf: archiveFile)
        check(loaded.plannedClimb == climb && loaded.route == bike.route &&
            loaded.identity == WatchRouteIdentityV1(archive: bike) && archiveBytesAfter == archiveBytes,
            "The climb is read with the route and never written into its archive")
        let preview = try SavedRouteMapPreviewFactory.make(loaded, now: { timestamp })
        check(preview.climb == climb &&
            preview.details(distance: "2.6 km", usesMetricSystem: true, locale: english) == "2.6 km · 118 m climb" &&
            preview.details(distance: "1.6 mi", usesMetricSystem: false, locale: english) == "1.6 mi · 386 ft climb",
            "The card shows the climb beside the distance")
        fixture.library.savePlannedClimb(RouteClimbV1(ascentMeters: -1, descentMeters: 0), for: bike)
        fixture.library.savePlannedClimb(RouteClimbV1(ascentMeters: .infinity, descentMeters: 0), for: bike)
        check(try fixture.library.mapSelection(for: summary).plannedClimb == climb,
            "A figure that is not a climb never replaces the kept one")
        var odd = loaded
        odd.plannedClimb = RouteClimbV1(ascentMeters: 200_000, descentMeters: 0)
        check(try SavedRouteMapPreviewFactory.make(odd, now: { timestamp }).climb == nil,
            "A figure too large to be a climb is not shown")

        for provider in [RouteProviderPolicyV1.importedGPX, RouteProviderPolicyV1.mapKitSavedOnPhone] {
            let other = try archive(route(provider: provider))
            let otherSummary = try fixture.install(other)
            fixture.library.savePlannedClimb(climb, for: other)
            let otherSelection = try fixture.library.mapSelection(for: otherSummary)
            check(otherSelection.plannedClimb == nil &&
                fixture.library.elevationSidecar(for: PhoneRouteLibrary.elevationBinding(for: other))?.plannedClimb == nil,
                "A GPX or Apple Maps route never gets a planned climb")
        }

        try fixture.library.delete(summary)
        check(fixture.library.elevationSidecar(for: PhoneRouteLibrary.elevationBinding(for: bike)) == nil,
            "Deleting the route deletes its climb")
        let card = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/SavedRouteMapPreview.swift", encoding: .utf8)
        check(card.contains("Text(preview.details(distance: distance))"),
            "The saved-route card draws the distance and climb line")
    }

    /// A saved Bicino bike route shows where it is walked or crosses by
    /// ferry: a line on its card and marks along its line on the map. The
    /// stretches live beside the archive, as ranges of its points.
    private static func testPlannedStretchesOnTheCardAndTheLine() throws {
        let english = Locale(identifier: "en_US")
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let points: [RouteCoordinateV1] = [
            RouteCoordinateV1(latitude: 38.7061, longitude: -9.1445),
            RouteCoordinateV1(latitude: 38.7055, longitude: -9.1450),
            RouteCoordinateV1(latitude: 38.7050, longitude: -9.1456),
            RouteCoordinateV1(latitude: 38.6890, longitude: -9.1478),
            RouteCoordinateV1(latitude: 38.6880, longitude: -9.1470)
        ]
        let bike = try archive(route(provider: RouteProviderPolicyV1.valhallaSavedOnPhone, points: points))
        let summary = try fixture.install(bike)
        let noStretches: [SavedRouteStretchV1] = try fixture.library.mapSelection(for: summary).plannedStretches
        check(noStretches.isEmpty, "A Bicino route saved without stretches has none")

        let pier = SavedRouteStretchV1(kind: .walk, meters: 164, startIndex: 0, endIndex: 2)
        let crossing = SavedRouteStretchV1(kind: .ferry, meters: 1_842, startIndex: 2, endIndex: 3)
        let archiveFile = try fixture.store.record(matching: WatchRouteIdentityV1(archive: bike), now: fixture.clock.now).fileURL
        let archiveBytes = try Data(contentsOf: archiveFile)
        fixture.library.savePlannedStretches([pier, crossing], for: bike)
        let loaded = try fixture.library.mapSelection(for: summary)
        let archiveBytesAfter = try Data(contentsOf: archiveFile)
        check(loaded.plannedStretches == [pier, crossing] && loaded.route == bike.route &&
            archiveBytesAfter == archiveBytes,
            "The stretches are read with the route and never written into its archive")

        let preview = try SavedRouteMapPreviewFactory.make(loaded, now: { timestamp })
        let kinds: [MapRouteStretch.Kind] = preview.overlay.stretches.map(\.kind)
        let counts: [Int] = preview.overlay.stretches.map(\.polyline.pointCount)
        check(kinds == [MapRouteStretch.Kind.walk, MapRouteStretch.Kind.ferry] && counts == [3, 2] &&
            preview.overlay.polyline.pointCount == 5,
            "The map marks each stretch along its own part of the line: \(counts)")
        let line: String? = preview.stretchSummary(usesMetricSystem: true, locale: english)
        let milesLine: String? = preview.stretchSummary(usesMetricSystem: false, locale: english)
        check(line == "Includes 160 m on foot and a 1.8 km ferry." &&
            milesLine == "Includes 550 ft on foot and a 1.1 mi ferry.",
            "The card says how much is not ridden: \(line ?? "nil") / \(milesLine ?? "nil")")

        // The climb and the stretches share the sidecar without replacing each other.
        let climb = RouteClimbV1(ascentMeters: 26, descentMeters: 20)
        fixture.library.savePlannedClimb(climb, for: bike)
        let both = try fixture.library.mapSelection(for: summary)
        check(both.plannedClimb == climb && both.plannedStretches == [pier, crossing],
            "Saving the climb keeps the stretches")
        fixture.library.savePlannedStretches([crossing], for: bike)
        let replaced = try fixture.library.mapSelection(for: summary)
        check(replaced.plannedClimb == climb && replaced.plannedStretches == [crossing],
            "Saving stretches keeps the climb")

        // Ranges that do not fit the route are neither stored nor drawn.
        let outside = SavedRouteStretchV1(kind: .walk, meters: 120, startIndex: 3, endIndex: 5)
        let backwards = SavedRouteStretchV1(kind: .walk, meters: 120, startIndex: 2, endIndex: 2)
        let endless = SavedRouteStretchV1(kind: .ferry, meters: .infinity, startIndex: 0, endIndex: 1)
        for odd in [outside, backwards, endless] {
            fixture.library.savePlannedStretches([odd], for: bike)
        }
        check(try fixture.library.mapSelection(for: summary).plannedStretches == [crossing],
            "A stretch outside the route never replaces the kept ones")
        var oddSelection = replaced
        oddSelection.plannedStretches = [outside, crossing, backwards]
        let oddPreview = try SavedRouteMapPreviewFactory.make(oddSelection, now: { timestamp })
        check(oddPreview.stretches == [crossing] && oddPreview.overlay.stretches.count == 1,
            "A stretch outside the route is not drawn")

        let plain = try SavedRouteMapPreviewFactory.make(selection(bike), now: { timestamp })
        check(plain.stretchSummary() == nil && plain.overlay.stretches.isEmpty,
            "A route without stretches has no line and no marks")

        for provider in [RouteProviderPolicyV1.importedGPX, RouteProviderPolicyV1.mapKitSavedOnPhone] {
            let other = try archive(route(provider: provider, points: points))
            let otherSummary = try fixture.install(other)
            fixture.library.savePlannedStretches([pier], for: other)
            let otherStretches: [SavedRouteStretchV1] = try fixture.library.mapSelection(for: otherSummary).plannedStretches
            check(otherStretches.isEmpty &&
                fixture.library.elevationSidecar(for: PhoneRouteLibrary.elevationBinding(for: other))?.plannedStretches == nil,
                "A GPX or Apple Maps route never gets stretches")
        }

        try fixture.library.delete(summary)
        check(fixture.library.elevationSidecar(for: PhoneRouteLibrary.elevationBinding(for: bike)) == nil,
            "Deleting the route deletes its stretches")
        let card = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/SavedRouteMapPreview.swift", encoding: .utf8)
        let map = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/MapView.swift", encoding: .utf8)
        let cardSaysIt: Bool = card.contains("if let stretches = preview.stretchSummary() {")
        let mapDrawsThem: Bool = map.contains("mapView.addOverlays(preview.stretches.map(\\.polyline), level: .aboveRoads)")
        let mapStylesThem: Bool = map.contains("displayedSavedRouteStretches.first(where: { $0.polyline === overlay })")
        check(cardSaysIt && mapDrawsThem && mapStylesThem,
            "The saved-route card says it and the map marks the stretches")
    }

    private static func testLibraryReadsAndWatchIndependence() throws {
        for provider in [RouteProviderPolicyV1.importedGPX, RouteProviderPolicyV1.strava] {
            let fixture = LibraryFixture()
            defer { fixture.cleanup() }
            let saved = try archive(route(provider: provider),
                deadline: provider == RouteProviderPolicyV1.strava ? timestamp.addingTimeInterval(600) : nil)
            let summary = try fixture.install(saved)
            _ = fixture.library.rename(summary, to: "My renamed ride")
            let record = try fixture.store.record(matching: WatchRouteIdentityV1(archive: saved), now: fixture.clock.now)
            let data = try Data(contentsOf: record.fileURL)
            let attributes = try FileManager.default.attributesOfItem(atPath: record.fileURL.path)
            let beforeDefaults = fixture.defaults.dictionaryRepresentation()
            let beforeWatch = fixture.connectivity.sideEffects
            let loaded = try fixture.library.mapSelection(for: summary)
            check(loaded.displayName == "My renamed ride", "Preview uses the local alias")
            check(loaded.identity == WatchRouteIdentityV1(archive: saved), "Preview reads the exact identity")
            check(loaded.route == saved.route, "Preview keeps canonical archive geometry and metadata")
            check(loaded.createdAt == saved.createdAt && loaded.deleteAfter == saved.deleteAfter, "Preview keeps retention metadata")
            check(try Data(contentsOf: record.fileURL) == data, "Preview does not rewrite the archive")
            let afterAttributes = try FileManager.default.attributesOfItem(atPath: record.fileURL.path)
            check(attributes[.modificationDate] as? Date == afterAttributes[.modificationDate] as? Date, "Preview does not touch the archive")
            check(NSDictionary(dictionary: beforeDefaults).isEqual(to: fixture.defaults.dictionaryRepresentation()), "Preview does not write preferences")
            check(fixture.connectivity.sideEffects == beforeWatch, "Preview has no Watch side effects")

            let identity = loaded.identity
            fixture.connectivity.onRouteAcknowledgement?(WatchRouteSyncMessageV1(
                operation: .acknowledge, identity: identity, status: .rejected, errorCode: "test_rejection"))
            let rejectedEffects = fixture.connectivity.sideEffects
            _ = try fixture.library.mapSelection(for: summary)
            check(fixture.connectivity.sideEffects == rejectedEffects, "Rejected Watch sync does not block local preview")
            try fixture.library.sendToWatch(summary)
            for status in [WatchRouteSyncStatusV1.ready, .rejected] {
                let effects = fixture.connectivity.sideEffects
                _ = try fixture.library.mapSelection(for: summary)
                check(fixture.connectivity.sideEffects == effects, "Transferring/ready reads have no Watch effects")
                fixture.connectivity.onRouteAcknowledgement?(WatchRouteSyncMessageV1(
                    operation: .acknowledge, identity: identity, status: status,
                    errorCode: status == .rejected ? "test_rejection" : nil))
            }
        }
    }

    private static func testMissingReplacedAndCorruptArchives() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let first = try archive(route())
        let summary = try fixture.install(first)
        let missing = PlannedRouteSummaryV1(archive: try archive(route()))
        failure { _ = try fixture.library.mapSelection(for: missing) }
        let otherHash = PlannedRouteSummaryV1(archive: try archive(route(id: first.routeID, name: "Other content")))
        failure { _ = try fixture.library.mapSelection(for: otherHash) }
        let newArchive = try archive(route(id: first.routeID, revision: 2))
        let newest = try fixture.install(newArchive)
        failure { _ = try fixture.library.mapSelection(for: summary) }
        check(try fixture.library.mapSelection(for: newest).identity == WatchRouteIdentityV1(archive: newArchive), "Stale read never silently substitutes the new revision")
        let record = try fixture.store.record(matching: WatchRouteIdentityV1(archive: newArchive), now: timestamp)
        try Data("corrupt archive".utf8).write(to: record.fileURL)
        let message = failure { _ = try fixture.library.mapSelection(for: newest) }
        check(!message.isEmpty, "Corruption returns a user-visible explanation")
        check(fixture.library.routes.isEmpty, "Corrupt archive is pruned through normal library reload")
    }

    private static func testExpiryAndDeletion() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let deadline = timestamp.addingTimeInterval(60)
        let saved = try archive(route(provider: RouteProviderPolicyV1.strava), deadline: deadline)
        let summary = try fixture.install(saved)
        fixture.clock.now = deadline.addingTimeInterval(-0.001)
        _ = try fixture.library.mapSelection(for: summary)
        fixture.clock.now = deadline
        let message = failure { _ = try fixture.library.mapSelection(for: summary) }
        check(message == SavedRouteMapError.expired(fixture.library.displayName(for: summary)).localizedDescription, "Exact deadline returns an expiry error")
        check(fixture.library.routes.isEmpty, "Expiry publishes removal to existing previews")
        let gpx = try archive(route())
        let local = try fixture.install(gpx)
        try fixture.library.delete(local)
        failure { _ = try fixture.library.mapSelection(for: local) }
        check(fixture.library.routes.isEmpty, "Deleted routes cannot remain selected")
    }

    private static func testFactoryAndCoordinateBoundary() throws {
        for points in [
            [RouteCoordinateV1(latitude: 51.5, longitude: -0.1), RouteCoordinateV1(latitude: 51.501, longitude: -0.099)],
            [RouteCoordinateV1(latitude: 31.23, longitude: 121.47), RouteCoordinateV1(latitude: 31.231, longitude: 121.471)]
        ] {
            let saved = try archive(route(points: points))
            let preview = try SavedRouteMapPreviewFactory.make(selection(saved), now: { timestamp })
            var actual = Array(repeating: CLLocationCoordinate2D(), count: points.count)
            preview.overlay.polyline.getCoordinates(&actual, range: NSRange(location: 0, length: actual.count))
            for index in points.indices {
                let expected = SavedRouteMapPreviewFactory.displayCoordinate(CLLocationCoordinate2D(latitude: points[index].latitude, longitude: points[index].longitude))
                check(abs(actual[index].latitude - expected.latitude) < 1e-7 && abs(actual[index].longitude - expected.longitude) < 1e-7, "Ordered coordinates convert exactly once at display boundary")
            }
            let expectedFinish = actual[actual.count - 1]
            let finish = preview.overlay.finishCoordinate
            check(abs(finish.latitude - expectedFinish.latitude) < 1e-7 && abs(finish.longitude - expectedFinish.longitude) < 1e-7, "Finish marker uses the final converted route coordinate")
            check(saved.route.points == points, "Factory leaves WGS-84 archive points unchanged")
            check(preview.displayName == "Local alias" && preview.sourceLabel == "Start" && preview.attribution == saved.route.provider.attribution, "Factory preserves display metadata")
            check(preview.climb == nil && preview.details(distance: "300 m") == "300 m", "A route without a planned climb shows its distance alone")
            failure {
                _ = try SavedRouteMapPreviewFactory.make(selection(saved), now: { timestamp }, convert: { _ in
                    CLLocationCoordinate2D(latitude: .nan, longitude: 0)
                })
            }
        }
        let deadline = timestamp.addingTimeInterval(10)
        let strava = try archive(route(provider: RouteProviderPolicyV1.strava), deadline: deadline)
        failure { _ = try SavedRouteMapPreviewFactory.make(selection(strava), now: { deadline }) }
        var time = timestamp
        failure {
            _ = try SavedRouteMapPreviewFactory.make(selection(strava), now: { time }, convert: { coordinate in
                time = deadline
                return coordinate
            })
        }
        let largePoints = (0..<50_000).map {
            RouteCoordinateV1(latitude: 51.5 + Double($0) * 0.0000001, longitude: -0.1)
        }
        let largeRoute = route(points: largePoints)
        let large = SavedRouteMapSelection(identity: WatchRouteIdentityV1(routeID: largeRoute.id, revision: 1, contentHash: String(repeating: "a", count: 64)), displayName: "Large GPX", route: largeRoute, createdAt: timestamp, deleteAfter: nil)
        var conversions = 0
        let preview = try SavedRouteMapPreviewFactory.make(large, now: { timestamp }, convert: {
            conversions += 1
            return $0
        })
        let map = PreviewRecordingMap(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator()
        for _ in 0..<100 { update(coordinator, map: map, preview: preview.overlay) }
        check(conversions == 50_000, "Maximum-size GPX converts once, not on view updates")
        check(map.additions == 1 && map.fits.count == 1, "Maximum-size GPX reuses one overlay and one fit")
        let tooLargeRoute = route(points: largePoints + [largePoints.last!])
        let tooLarge = SavedRouteMapSelection(identity: WatchRouteIdentityV1(routeID: tooLargeRoute.id, revision: 1, contentHash: large.identity.contentHash), displayName: "Too large", route: tooLargeRoute, createdAt: timestamp, deleteAfter: nil)
        failure { _ = try SavedRouteMapPreviewFactory.make(tooLarge, now: { timestamp }) }
    }

    private static func update(
        _ coordinator: MapViewContainer.Coordinator, map: PreviewRecordingMap,
        preview: MapSavedRouteOverlay? = nil, route: MKRoute? = nil,
        alternatives: [MapRouteAlternative] = [], selected: UUID? = nil,
        navigating: Bool = false, calculating: Bool = false,
        authorized: Bool = true, padding: CGFloat? = 300
    ) {
        coordinator.mapView = map
        coordinator.isNavigating = navigating
        coordinator.isUserLocationAuthorized = authorized
        map.delegate = coordinator
        coordinator.updateRouteOverlays(on: map, route: route, alternatives: alternatives,
            selectedAlternativeID: selected, routePlanningBottomPadding: 300,
            location: nil, simulatedPosition: nil, isSimulationMode: false,
            isNavigating: navigating, isUserLocationAuthorized: authorized,
            isFreePanActive: coordinator.isFreePanActive(mapView: map,
                isOfflineMapSelectionActive: coordinator.offlineMapSelectionFrame != nil,
                includesSavedRoutePreview: false),
            savedRoutePreview: preview, savedRoutePreviewBottomPadding: padding,
            isRouteCalculationActive: calculating)
    }

    private static func testPausedRidePreview() {
        let map = PreviewRecordingMap(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator()
        let start = [CLLocationCoordinate2D(latitude: 48, longitude: 8),
                     CLLocationCoordinate2D(latitude: 48.01, longitude: 8.01)]
        let end = [CLLocationCoordinate2D(latitude: 48.04, longitude: 8.05),
                   CLLocationCoordinate2D(latitude: 48.05, longitude: 8.06)]
        let first = MKPolyline(coordinates: start, count: start.count)
        let last = MKPolyline(coordinates: end, count: end.count)
        let preview = MapSavedRouteOverlay(identity: "paused", polyline: first, additionalSegments: [last])
        update(coordinator, map: map, preview: preview)
        update(coordinator, map: map, preview: preview)
        check(map.additions == 2 && map.overlays.count == 2, "No line joins the two legs across a pause")
        check(map.fits.count == 1 && map.fits[0].0.width >= last.boundingMapRect.maxX - first.boundingMapRect.minX - 0.1,
              "The camera fits both legs once")
        check(abs(preview.finishCoordinate.longitude - end[1].longitude) < 0.00001,
              "Finish is on the final leg")
        update(coordinator, map: map)
        check(map.overlays.isEmpty && map.removals == 2, "Hiding removes every leg")
    }

    private static func testBikeLanesOverlayOrder() {
        func order(_ map: MKMapView) -> [ObjectIdentifier] {
            map.overlays.map { ObjectIdentifier($0 as AnyObject) }
        }
        func ids(_ overlays: MKOverlay...) -> [ObjectIdentifier] {
            overlays.map { ObjectIdentifier($0 as AnyObject) }
        }
        for contoursFirst in [true, false] {
            let map = PreviewRecordingMap()
            let coordinator = MapViewContainer.Coordinator()
            let route = MKPolyline()
            map.addOverlay(route, level: .aboveRoads)
            let contours = MKTileOverlay(urlTemplate: nil)
            let lanes = MKTileOverlay(urlTemplate: nil)
            if contoursFirst {
                coordinator.updateTopographyOverlay(contours, on: map)
                coordinator.updateBikeLanesOverlay(lanes, on: map)
            } else {
                coordinator.updateBikeLanesOverlay(lanes, on: map)
                coordinator.updateTopographyOverlay(contours, on: map)
            }
            let when = contoursFirst ? "contours first" : "lanes first"
            check(order(map) == ids(contours, lanes, route), "Bike lanes sit between contours and the route (\(when))")

            let refreshed = MKTileOverlay(urlTemplate: nil)
            coordinator.updateTopographyOverlay(refreshed, on: map)
            check(order(map) == ids(refreshed, lanes, route), "Replacing contours keeps the lanes above them (\(when))")

            let additions = map.additions
            coordinator.updateBikeLanesOverlay(lanes, on: map)
            check(map.additions == additions, "Unchanged bike lanes do not churn overlays (\(when))")

            coordinator.updateBikeLanesOverlay(nil, on: map)
            check(order(map) == ids(refreshed, route), "Turning lanes off removes only the lanes (\(when))")
            check(coordinator.mapView(map, rendererFor: lanes) is MKTileOverlayRenderer,
                  "Bike lanes never use the blue route renderer (\(when))")

            coordinator.updateBikeLanesOverlay(lanes, on: map)
            check(order(map) == ids(refreshed, lanes, route), "Turning lanes on again returns above contours (\(when))")
            coordinator.updateTopographyOverlay(nil, on: map)
            check(order(map) == ids(lanes, route), "Lanes stay below the route without contours (\(when))")
            check(map.fits.isEmpty, "Bike lanes cannot move the camera (\(when))")
        }
    }

    private static func testOverlayOwnershipAndCamera() throws {
        let topoMap = PreviewRecordingMap()
        let initialCameraUpdates = topoMap.cameraUpdates
        let initialRegionUpdates = topoMap.regionUpdates
        let topoCoordinator = MapViewContainer.Coordinator()
        let routeOverlay = MKPolyline()
        topoMap.addOverlay(routeOverlay, level: .aboveRoads)
        let firstTopo = MKTileOverlay(urlTemplate: nil)
        let secondTopo = MKTileOverlay(urlTemplate: nil)
        topoCoordinator.updateTopographyOverlay(firstTopo, on: topoMap)
        check(topoMap.overlays.first === firstTopo && topoMap.overlays.last === routeOverlay, "Contours are below an existing route")
        let additions = topoMap.additions
        topoCoordinator.updateTopographyOverlay(firstTopo, on: topoMap)
        check(topoMap.additions == additions, "An unchanged companion does not churn overlays")
        topoCoordinator.updateTopographyOverlay(secondTopo, on: topoMap)
        check(topoMap.overlays.first === secondTopo && topoMap.overlays.last === routeOverlay, "Replacing contours preserves route painter order")
        topoCoordinator.updateTopographyOverlay(nil, on: topoMap)
        check(topoMap.overlays.count == 1 && topoMap.overlays.first === routeOverlay, "Contour removal owns only the contour layer")
        check(topoMap.fits.isEmpty && topoMap.cameraUpdates == initialCameraUpdates && topoMap.regionUpdates == initialRegionUpdates, "Contour selection cannot move the route camera")
        check(topoCoordinator.mapView(topoMap, rendererFor: firstTopo) is MKTileOverlayRenderer, "Contour content never uses the blue route renderer")
        let saved = try archive(route())
        let preview = try SavedRouteMapPreviewFactory.make(selection(saved), now: { timestamp })
        let map = PreviewRecordingMap(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        map.resetRegionUpdates()
        let coordinator = MapViewContainer.Coordinator()
        let unrelated = MKPolyline(coordinates: [CLLocationCoordinate2D(latitude: 0, longitude: 0), CLLocationCoordinate2D(latitude: 0.1, longitude: 0.1)], count: 2)
        map.addOverlay(unrelated, level: .aboveLabels)
        update(coordinator, map: map, preview: preview.overlay, padding: nil)
        check(map.fits.isEmpty && map.userTrackingMode == .none, "Wait for measured layout without following location")
        check(coordinator.displayedSavedRouteFinishAnnotation?.title == "Finish" && coordinator.displayedSavedRouteFinishAnnotation?.coordinate.latitude == preview.overlay.finishCoordinate.latitude && coordinator.displayedSavedRouteFinishAnnotation?.coordinate.longitude == preview.overlay.finishCoordinate.longitude, "Saved preview installs a finish annotation at the route endpoint")
        let finishView = coordinator.mapView(map, viewFor: SavedRouteFinishAnnotation()) as? MKMarkerAnnotationView
        check(finishView?.glyphImage != nil && finishView?.markerTintColor == .systemGreen, "Finish annotation uses a native flag marker")
        update(coordinator, map: map, preview: preview.overlay)
        check(map.fits.count == 1 && map.fits[0].1.bottom == 300, "Fit once using actual card padding")
        let owned = coordinator.displayedSavedRouteOverlay
        let beforeAdds = map.additions
        let beforeRemoves = map.removals
        update(coordinator, map: map, preview: preview.overlay, padding: 330)
        check(map.additions == beforeAdds && map.removals == beforeRemoves && map.fits.count == 1, "Ordinary layout update does not rebuild or refit")
        check(coordinator.displayedSavedRouteOverlay === owned, "Unchanged immutable identity reuses polyline")
        coordinator.updateUserTrackingMode(mapView: map, isNavigating: false, isOfflineMapSelectionActive: false)
        coordinator.updateInitialRegionIfNeeded(mapView: map, location: CLLocation(latitude: 40, longitude: 0), simulatedPosition: nil, isSimulationMode: false,
            isFreePanActive: coordinator.isFreePanActive(mapView: map, isOfflineMapSelectionActive: false))
        check(map.userTrackingMode == .none && map.regionUpdates == 0, "Location changes cannot steal preview camera")
        let renderer = coordinator.mapView(map, rendererFor: preview.overlay.polyline) as! MKPolylineRenderer
        check(renderer.lineWidth == 4 && abs(renderer.alpha - 0.65) < 0.001 && renderer.lineCap == .round && renderer.lineJoin == .round, "Saved route has distinct rounded thinner styling")
        check(map.levels.last == .aboveRoads, "Saved route is above roads")

        let revision = MapSavedRouteOverlay(identity: WatchRouteIdentityV1(routeID: saved.routeID, revision: 2, contentHash: saved.contentHash), polyline: preview.overlay.polyline)
        update(coordinator, map: map, preview: revision)
        check(map.fits.count == 2, "Same UUID with a new revision fits anew")
        let changedHash = MapSavedRouteOverlay(identity: WatchRouteIdentityV1(routeID: saved.routeID, revision: 2, contentHash: String(repeating: "b", count: 64)), polyline: preview.overlay.polyline)
        update(coordinator, map: map, preview: changedHash)
        check(map.fits.count == 3, "Same UUID and revision with changed hash is a new preview")
        update(coordinator, map: map)
        check(map.overlays.count == 1 && map.overlays[0] === unrelated && coordinator.displayedSavedRouteFinishAnnotation == nil, "Hide removes only the saved overlay and its finish marker")
        check(map.userTrackingMode == .follow && coordinator.displayedSavedRouteIdentity == nil, "Hide releases identity and restores permitted follow")
        update(coordinator, map: map, preview: preview.overlay)
        map.selectedAnnotations = [DestinationAnnotation()]
        update(coordinator, map: map)
        check(map.userTrackingMode == .none, "Hide preserves destination free pan")
        map.selectedAnnotations = []
        update(coordinator, map: map, preview: preview.overlay)
        update(coordinator, map: map, authorized: false)
        check(map.userTrackingMode == .none, "Hide does not follow without location authorization")
        update(coordinator, map: map, preview: preview.overlay)
        coordinator.offlineMapSelectionFrame = CGRect(x: 0, y: 0, width: 100, height: 100)
        update(coordinator, map: map, preview: preview.overlay)
        check(coordinator.displayedSavedRouteOverlay == nil && map.userTrackingMode == .none, "Offline-area selection takes control without destroying unrelated overlays")
        coordinator.offlineMapSelectionFrame = nil

        let navigation = PreviewRecordingRoute(preview.overlay.polyline)
        let alternativeID = UUID()
        let alternatives = [MapRouteAlternative(id: alternativeID, route: navigation)]
        update(coordinator, map: map, preview: preview.overlay, alternatives: alternatives)
        check(coordinator.displayedSavedRouteOverlay == nil && coordinator.lastRouteAlternatives == alternatives, "Calculated alternatives outrank saved previews")
        let foreignRenderer = map.renderer(for: unrelated) as! MKPolylineRenderer
        foreignRenderer.lineWidth = 17
        coordinator.updateSelectedRouteAlternative(alternativeID, on: map)
        check(foreignRenderer.lineWidth == 17, "Alternative selection does not restyle foreign polylines")
        update(coordinator, map: map, preview: preview.overlay, route: navigation, alternatives: alternatives, navigating: true)
        check(coordinator.lastRoute === navigation && coordinator.lastRouteAlternatives.isEmpty && coordinator.displayedSavedRouteOverlay == nil, "Active navigation beats even late alternatives")
        let navigationAdds = map.additions
        let navigationRemoves = map.removals
        update(coordinator, map: map, route: navigation, navigating: true)
        check(map.additions == navigationAdds && map.removals == navigationRemoves, "Clearing a suppressed preview does not reinstall unchanged navigation")
        update(coordinator, map: map, preview: preview.overlay, calculating: true)
        check(coordinator.displayedSavedRouteOverlay == nil, "In-flight directions calculations suppress stale saved previews")
        check(map.overlays.contains(where: { $0 === unrelated }), "All transitions preserve unrelated overlays")
    }

    private static func testOfflineNavigationOverlayOwnership() throws {
        let saved = try archive(route())
        let preview = try SavedRouteMapPreviewFactory.make(selection(saved), now: { timestamp })
        let map = PreviewRecordingMap(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator()
        let foreign = MKPolyline(coordinates: [CLLocationCoordinate2D(latitude: 1, longitude: 1),
            CLLocationCoordinate2D(latitude: 1.001, longitude: 1.001)], count: 2)
        map.addOverlay(foreign, level: .aboveLabels)
        update(coordinator, map: map, preview: preview.overlay)
        func navigate(_ polyline: MKPolyline?, active: Bool) {
            coordinator.updateRouteOverlays(on: map, route: nil, alternatives: [],
                selectedAlternativeID: nil, routePlanningBottomPadding: 300,
                location: nil, simulatedPosition: nil, isSimulationMode: false,
                isNavigating: active, isUserLocationAuthorized: true, isFreePanActive: false,
                savedRoutePreview: preview.overlay, offlineNavigationPolyline: polyline)
        }
        navigate(preview.overlay.polyline, active: true)
        check(coordinator.displayedSavedRouteOverlay == nil && coordinator.displayedSavedRouteFinishAnnotation == nil,
            "Offline navigation removes the display-only saved layer")
        check(coordinator.lastOfflineNavigationPolyline === preview.overlay.polyline && map.overlays.count == 2,
            "Offline navigation installs only its active polyline and preserves foreign overlays")
        let additions = map.additions
        navigate(preview.overlay.polyline, active: true)
        check(map.additions == additions, "GPS/UI updates reuse the active offline polyline")
        let renderer = coordinator.mapView(map, rendererFor: preview.overlay.polyline) as! MKPolylineRenderer
        check(renderer.lineWidth == 6, "Offline navigation is styled as active navigation, not a saved preview")
        navigate(nil, active: false)
        check(coordinator.lastOfflineNavigationPolyline == nil && map.overlays.contains { $0 === foreign },
            "Stopping offline navigation releases only its owned geometry")
        check(coordinator.displayedSavedRouteOverlay != nil,
            "Ordinary GPX/Strava previews still work after offline navigation stops")

        // A saved route's walks and ferries are marked on the navigated line.
        let line: MKPolyline = preview.overlay.polyline
        let walkLine: MKPolyline = MKPolyline(points: line.points(), count: 2)
        let ferryLine: MKPolyline = MKPolyline(points: line.points() + 1, count: 2)
        let walkMark = MapRouteStretch(kind: .walk, polyline: walkLine)
        let ferryMark = MapRouteStretch(kind: .ferry, polyline: ferryLine)
        func navigateMarked(_ marks: [MapRouteStretch], active: Bool = true, route: MKRoute? = nil) {
            coordinator.updateRouteOverlays(on: map, route: route, alternatives: [],
                selectedAlternativeID: nil, routePlanningBottomPadding: 300,
                location: nil, simulatedPosition: nil, isSimulationMode: false,
                isNavigating: active, isUserLocationAuthorized: true, isFreePanActive: false,
                savedRoutePreview: preview.overlay, offlineNavigationPolyline: active ? line : nil,
                offlineNavigationStretches: marks)
        }
        func index(of overlay: MKOverlay) -> Int? { map.overlays.firstIndex { $0 === overlay } }
        navigateMarked([walkMark, ferryMark])
        let lineIndex: Int = index(of: line) ?? Int.max
        let walkIndex: Int = index(of: walkLine) ?? -1
        let ferryIndex: Int = index(of: ferryLine) ?? -1
        let marksFollowLine: Bool = lineIndex < walkIndex && lineIndex < ferryIndex
        let bothMarks: [MapRouteStretch] = [walkMark, ferryMark]
        check(marksFollowLine && coordinator.lastOfflineNavigationStretches == bothMarks,
            "Offline navigation adds a saved route's walk and ferry marks after its line")
        let scale: CGFloat = max(map.traitCollection.displayScale, 1)
        let walkWidth: CGFloat = 6 * 0.875 / scale
        let ferryWidth: CGFloat = 6 * 0.625 / scale
        let walkRenderer = coordinator.mapView(map, rendererFor: walkLine) as! MKPolylineRenderer
        let walkIsDotted: Bool = walkRenderer.strokeColor == .white && walkRenderer.lineDashPattern?.count == 2
        check(walkIsDotted && abs(walkRenderer.lineWidth - walkWidth) < 0.001,
            "The walk is dotted at the navigation line's width")
        let ferryRenderer = coordinator.mapView(map, rendererFor: ferryLine) as! MKPolylineRenderer
        let ferryIsDashed: Bool = ferryRenderer.strokeColor == .white && ferryRenderer.lineDashPattern?.count == 2
        check(ferryIsDashed && abs(ferryRenderer.lineWidth - ferryWidth) < 0.001,
            "The ferry is dashed at the navigation line's width")
        let lineRenderer = coordinator.mapView(map, rendererFor: line) as! MKPolylineRenderer
        check(lineRenderer.lineWidth == 6 && lineRenderer.lineDashPattern == nil,
            "The navigated line itself stays solid")
        let markedAdditions: Int = map.additions
        let markedRemovals: Int = map.removals
        navigateMarked([walkMark, ferryMark])
        check(map.additions == markedAdditions, "GPS/UI updates reuse the marks")
        // ContentView wraps the coordinator's polylines anew on every update.
        let rewrapped: [MapRouteStretch] = [
            MapRouteStretch(kind: .walk, polyline: walkLine),
            MapRouteStretch(kind: .ferry, polyline: ferryLine)
        ]
        navigateMarked(rewrapped)
        check(map.additions == markedAdditions && map.removals == markedRemovals,
            "Newly wrapped marks over the same lines are not redrawn")
        navigateMarked([walkMark])
        let onlyWalk: [MapRouteStretch] = [walkMark]
        let ferryGone: Bool = index(of: ferryLine) == nil && index(of: walkLine) != nil && index(of: line) != nil
        check(ferryGone && coordinator.lastOfflineNavigationStretches == onlyWalk,
            "Changed marks replace the drawn ones on the same line")
        navigateMarked([walkMark, ferryMark], route: PreviewRecordingRoute(line))
        check(coordinator.lastOfflineNavigationStretches.isEmpty && index(of: walkLine) == nil,
            "An online route never carries a saved route's marks")
        navigateMarked([walkMark, ferryMark], active: false)
        let marksGone: Bool = index(of: walkLine) == nil && index(of: ferryLine) == nil
        let foreignKept: Bool = map.overlays.contains { $0 === foreign }
        check(marksGone && foreignKept && coordinator.lastOfflineNavigationStretches.isEmpty,
            "Stopping removes the marks with the line and nothing else")
    }

    private static func testSavedMapKitPreview() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let saved = try archive(route(provider: RouteProviderPolicyV1.mapKitSavedOnPhone))
        let summary = try fixture.install(saved)
        let selection = try fixture.library.mapSelection(for: summary)
        let preview = try SavedRouteMapPreviewFactory.make(selection, now: { timestamp })
        check(preview.providerID == "apple.mapkit" && preview.attribution == "Apple Maps",
            "Saved MapKit previews retain Apple attribution, not GPX branding")
        check(preview.identity == WatchRouteIdentityV1(archive: saved) &&
            preview.overlay.polyline.pointCount == saved.route.points.count,
            "Saved MapKit preview uses the existing exact-identity overlay pipeline")
        let map = PreviewRecordingMap(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let coordinator = MapViewContainer.Coordinator()
        update(coordinator, map: map, preview: preview.overlay)
        update(coordinator, map: map, preview: preview.overlay)
        check(map.additions == 1 && map.fits.count == 1,
            "Saved MapKit overlays are reused, not repeatedly rebuilt or refitted")
        let effects = fixture.connectivity.sideEffects
        failure { try fixture.library.sendToWatch(summary) }
        check(fixture.connectivity.sideEffects == effects, "MapKit phone storage does not enable Watch transfer")
    }

    private static func testSettingsAction() throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanup() }
        let saved = try archive(route())
        let summary = try fixture.install(saved)
        var settingsPresented = true
        var accepted: SavedRouteMapPreview?
        let action = SavedRouteMapAction(isNavigationActive: false, show: { value in
            accepted = try SavedRouteMapPreviewFactory.make(value, now: { timestamp })
            settingsPresented = false
        })
        failure { try action.perform { throw SavedRouteMapError.unavailable("Missing") } }
        check(settingsPresented && accepted == nil, "Read failure leaves Settings presented")
        let expired = try archive(route(provider: RouteProviderPolicyV1.strava), deadline: timestamp.addingTimeInterval(1))
        let expiredAction = SavedRouteMapAction(isNavigationActive: false, show: { value in
            accepted = try SavedRouteMapPreviewFactory.make(value, now: { timestamp.addingTimeInterval(1) })
            settingsPresented = false
        })
        failure { try expiredAction.perform { selection(expired) } }
        check(settingsPresented && accepted == nil, "Expiry during presentation also leaves Settings presented")
        var loadedWhileNavigating = false
        let blocked = SavedRouteMapAction(isNavigationActive: true, show: action.show)
        failure {
            try blocked.perform {
                loadedWhileNavigating = true
                return try fixture.library.mapSelection(for: summary)
            }
        }
        check(!loadedWhileNavigating && settingsPresented, "Disabled navigation action cannot even load a route")
        try action.perform { try fixture.library.mapSelection(for: summary) }
        check(!settingsPresented && accepted?.identity == WatchRouteIdentityV1(archive: saved), "Validated success accepts the exact preview before dismissing Settings")
    }
}
