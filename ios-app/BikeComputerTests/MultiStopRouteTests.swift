import CoreLocation
import Foundation
import MapKit

/// Create a Route on the main map: multi-stop planning, touch-and-hold stops,
/// leg stitching, save/reload, offline navigation and the direct-navigation
/// boundary. Runs inside the offline-route host test executable.
@MainActor
private final class MultiStopFixture {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("multi-stop-\(UUID())")
    let suite = "multi-stop.\(UUID())"
    lazy var defaults = UserDefaults(suiteName: suite)!
    lazy var store = NavigationRouteFileStoreV1(rootDirectory: root)
    let watch = PhoneWatchConnectivityCoordinator()
    lazy var library = makeLibrary()
    let factory = TestNavigationDirectionsFactory()

    func makeLibrary() -> PhoneRouteLibrary {
        PhoneRouteLibrary(store: store, connectivity: watch, defaults: defaults, now: { [unowned self] in self.now })
    }

    func makePlanner(limits: NavigationRouteLimitsV1 = .production) -> MultiStopRoutePlanner {
        MultiStopRoutePlanner(directionsFactory: factory.makeTask, limits: limits, now: { [unowned self] in self.now })
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private enum Stops {
    static let homePoint = CLLocationCoordinate2D(latitude: 51.5000, longitude: -0.1000)
    static let canalPoint = CLLocationCoordinate2D(latitude: 51.5010, longitude: -0.1000)
    static let bakeryPoint = CLLocationCoordinate2D(latitude: 51.5020, longitude: -0.0980)
    static let stationPoint = CLLocationCoordinate2D(latitude: 51.5030, longitude: -0.0980)
    static let officePoint = CLLocationCoordinate2D(latitude: 51.5040, longitude: -0.1000)

    static let home = place("Home", homePoint)
    static let bakery = place("Bakery", bakeryPoint)
    static let office = place("Office", officePoint)

    static func place(
        _ label: String,
        _ coordinate: CLLocationCoordinate2D,
        origin: MultiStopRoutePlace.Origin = .search
    ) -> MultiStopRoutePlace {
        MultiStopRoutePlace(label: label, mapCoordinate: coordinate, origin: origin)!
    }

    static func request(_ places: [MultiStopRoutePlace]) -> MultiStopRouteRequest {
        MultiStopRouteRequest(places: places, transportType: RouteTransportTypes.cycling)
    }

    /// A MapKit-shaped leg: an empty first step, one turn, then arrival.
    static func leg(
        _ from: CLLocationCoordinate2D,
        via: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        turn: String,
        arrival: String = "Arrive at the destination",
        travelTime: TimeInterval
    ) -> TestRoute {
        TestRoute(steps: [
            TestRouteStep(instructions: "", coordinates: [from]),
            TestRouteStep(instructions: turn, coordinates: [from, via]),
            TestRouteStep(instructions: arrival, coordinates: [via, to])
        ], coordinates: [from, via, to], expectedTravelTime: travelTime)
    }

    static var homeToBakery: TestRoute {
        leg(homePoint, via: canalPoint, to: bakeryPoint,
            turn: "Turn right onto Canal Street", travelTime: 120)
    }

    static var bakeryToOffice: TestRoute {
        leg(bakeryPoint, via: stationPoint, to: officePoint,
            turn: "Turn left onto Station Road",
            arrival: "The destination is on your left", travelTime: 150)
    }

    static var homeToOffice: TestRoute {
        leg(homePoint, via: canalPoint, to: officePoint,
            turn: "Continue onto Canal Street", travelTime: 200)
    }

    static var officeToBakery: TestRoute {
        leg(officePoint, via: stationPoint, to: bakeryPoint,
            turn: "Turn left onto Station Road", travelTime: 100)
    }

    static func endpoints(_ task: TestNavigationDirectionsTask) -> [RouteCoordinateV1] {
        [task.request.source, task.request.destination].compactMap { item in
            guard let item else { return nil }
            let coordinate: CLLocationCoordinate2D
            if #available(iOS 26.0, macOS 26.0, *) {
                coordinate = item.location.coordinate
            } else {
                coordinate = item.placemark.coordinate
            }
            return RouteCoordinateV1(latitude: coordinate.latitude, longitude: coordinate.longitude)
        }
    }

    static func progress(_ planner: MultiStopRoutePlanner) -> [Int]? {
        if case .calculating(let completed, let total) = planner.state { return [completed, total] }
        return nil
    }

    static func isIdle(_ planner: MultiStopRoutePlanner) -> Bool {
        if case .idle = planner.state { return true }
        return false
    }

    static func fix(_ point: RouteCoordinateV1, at time: Date) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 4,
            timestamp: time
        )
    }
}

extension OfflineRouteSaveTests {
    static func multiStopRouteTests() throws {
        try multiStopOrderingAndStitching()
        try multiStopDraftEditingAndLimits()
        try multiStopReorderingReusesLegs()
        try multiStopStaleResultsAndCancellation()
        try multiStopLegFailuresAndRetry()
        try multiStopCarFallbackWhereCyclingIsUnavailable()
        try multiStopJoinsAndRouteLimits()
        try multiStopSaveReloadAndOfflineNavigation()
        try multiStopRoundTripNavigation()
        try multiStopPlaceResolution()
        try multiStopDirectNavigationIsolation()
        try multiStopCurrentLocationBesideBorder()
        try multiStopMapRouteCreation()
        try multiStopMapRouteCreationLimitsAndSave()
        try multiStopBicycleRouteService()
        try multiStopBicycleRouteFallbacks()
        try multiStopBicycleRouteDecoding()
        try multiStopRouteAlternativesAndSurfaces()
        try multiStopRouteClimb()
        try multiStopRouteWalksAndFerries()
        try multiStopShortestPathAndTravelModes()
    }

    private static func pump(timeout: TimeInterval = 2, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private static func fix(_ coordinate: CLLocationCoordinate2D, at time: Date) -> CLLocation {
        Stops.fix(RouteCoordinateV1(latitude: coordinate.latitude, longitude: coordinate.longitude), at: time)
    }

    /// Touch and hold on the main map fills the first empty stop, then adds
    /// stops before the destination; names arrive later without new requests.
    static func multiStopMapRouteCreation() throws {
        final class Names {
            var continuations: [CheckedContinuation<RouteDroppedPinName?, Never>] = []
        }
        let f = MultiStopFixture(); defer { f.cleanup() }
        let names = Names()
        let session = RouteCreationSession(planner: f.makePlanner(), defaults: f.defaults) { _ in
            await withCheckedContinuation { names.continuations.append($0) }
        }
        check(!session.isActive && session.addDroppedPin(at: Stops.officePoint) == nil,
            "Touch and hold adds nothing until a route is being created")

        session.begin(currentLocation: fix(Stops.homePoint, at: f.now))
        check(session.isActive && session.draft.stops.count == 2 &&
            session.draft.stops[0].place?.origin == .currentLocation &&
            session.draft.stops[1].place == nil && f.factory.tasks.isEmpty,
            "A new route starts at the rider and waits for a destination")
        check(!session.hasPickedPlace, "The start at the rider's position alone is nothing to lose")

        let destinationID = session.addDroppedPin(at: Stops.officePoint)
        check(destinationID == session.draft.stops[1].id &&
            session.draft.stops[1].place?.label == MultiStopRoutePlace.droppedPinLabel &&
            session.draft.stops[1].place?.origin == .droppedPin && f.factory.tasks.count == 1 &&
            pump { names.continuations.count == 1 },
            "The first pin fills the empty destination and plans at once")
        check(session.hasPickedPlace, "A picked place makes Cancel ask first")
        f.factory.tasks[0].succeed(with: [Stops.homeToOffice])
        check(session.currentPlan?.legs.count == 1, "The planned route is offered for saving")
        names.continuations[0].resume(returning: RouteDroppedPinName(title: "Office", subtitle: "London"))
        check(pump { session.draft.stops[1].place?.label == "Office" } &&
            session.draft.stops[1].place?.subtitle == "London" && f.factory.tasks.count == 1 &&
            session.currentPlan?.route.destination.label == "Office",
            "Reverse geocoding names the pin and reuses the calculated leg")

        let stopID = session.addDroppedPin(at: Stops.bakeryPoint)
        check(session.draft.stops.count == 3 && session.draft.stops[1].id == stopID &&
            session.draft.role(at: 1) == .stop(1) && session.draft.stops[2].place?.label == "Office" &&
            pump { names.continuations.count == 2 },
            "Later pins become stops just before the destination")
        if let stopID { session.removeOrClear(stopID: stopID) }
        names.continuations[1].resume(returning: RouteDroppedPinName(title: "Bakery", subtitle: nil))
        _ = pump(timeout: 0.2) { false }
        check(session.draft.stops.count == 2 && session.draft.stops[1].place?.label == "Office" &&
            session.currentPlan?.legs.count == 1,
            "A removed pin is never named back, and the earlier plan returns from the cache")

        if let destinationID { session.removeOrClear(stopID: destinationID) }
        check(session.draft.stops.count == 2 && session.draft.stops[1].place == nil && session.currentPlan == nil,
            "With only a start and a destination, removing one clears its place")

        session.search(forStopID: session.draft.stops[1].id)
        let searched = session.addDroppedPin(at: Stops.bakeryPoint)
        check(searched == session.draft.stops[1].id && session.searchingStopID == nil &&
            session.draft.stops[1].place?.origin == .droppedPin && pump { names.continuations.count == 3 },
            "Touch and hold while searching picks the place for the searched stop")
        names.continuations[2].resume(returning: nil)
        _ = pump(timeout: 0.2) { false }
        check(session.draft.stops[1].place?.label == MultiStopRoutePlace.droppedPinLabel,
            "A pin without a reverse-geocoded name keeps its placeholder")

        session.addStopAndSearch()
        let provisional = session.searchingStopID
        check(session.draft.stops.count == 3 && session.draft.stops[1].id == provisional &&
            session.draft.stops[1].place == nil,
            "Add Stop inserts an empty stop before the destination and searches for it")
        session.cancelSearch()
        check(session.draft.stops.count == 2 && session.searchingStopID == nil,
            "Cancelling that search removes the empty stop again")
        session.addStopAndSearch()
        session.choose(Stops.office)
        check(session.draft.stops.count == 3 && session.draft.stops[1].place == Stops.office &&
            session.searchingStopID == nil,
            "A chosen place keeps the added stop")

        session.travelMode = .walking
        check(f.factory.tasks.last?.request.transportType == .walking,
            "Changing the travel mode recalculates in that mode")
        session.end()
        check(!session.isActive && Stops.isIdle(session.planner) && session.searchingStopID == nil &&
            session.draft.stops.allSatisfy { $0.place == nil },
            "Cancel discards the route and its calculation")
        check(session.travelMode == .walking &&
            RouteCreationSession(planner: f.makePlanner(), defaults: f.defaults).travelMode == .walking &&
            RouteCreationSession(planner: f.makePlanner(), defaults: UserDefaults(suiteName: "route-mode-\(UUID())")!)
                .travelMode == .everyday,
            "The travel mode is remembered for the next route; Everyday is the first default")
    }

    /// A Valhalla-shaped leg as Bicino's bicycle route service returns it.
    private static func serviceRoute(
        _ from: CLLocationCoordinate2D,
        via: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        turn: String = "Turn right onto Canal Street."
    ) -> BicycleDetourServiceResponseV1.Route {
        func e6(_ coordinate: CLLocationCoordinate2D) -> [Int32] {
            [Int32((coordinate.latitude * 1_000_000).rounded()), Int32((coordinate.longitude * 1_000_000).rounded())]
        }
        return BicycleDetourServiceResponseV1.Route(
            provider: BicycleDetourServiceResponseV1.Provider(
                id: RouteProviderPolicyV1.valhallaDetour.providerID,
                attribution: RouteProviderPolicyV1.valhallaDetour.attribution
            ),
            travelMode: "bicycle",
            distanceMeters: 260,
            durationSeconds: 70,
            pointsE6: [e6(from), e6(via), e6(to)],
            maneuvers: [
                .init(type: 1, instruction: "Bike north.", beginShapeIndex: 0, endShapeIndex: 1,
                      lengthMeters: 110, timeSeconds: 30, bearingBefore: nil, bearingAfter: 0),
                .init(type: 10, instruction: turn, beginShapeIndex: 1, endShapeIndex: 2,
                      lengthMeters: 150, timeSeconds: 40, bearingBefore: 0, bearingAfter: 90),
                .init(type: 4, instruction: "You have arrived at your destination.", beginShapeIndex: 2,
                      endShapeIndex: 2, lengthMeters: 0, timeSeconds: 0, bearingBefore: 90, bearingAfter: nil)
            ]
        )
    }

    private static func serviceLeg(
        _ query: BicycleRouteQueryV1,
        via: CLLocationCoordinate2D
    ) throws -> NavigationRouteV1 {
        func point(_ coordinate: RouteCoordinateV1) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
        }
        return try BicycleDetourServiceConversionV1.route(
            from: serviceRoute(point(query.origin), via: via, to: point(query.destination)),
            sourceLabel: query.originLabel,
            destinationLabel: query.destinationLabel,
            localeIdentifier: query.localeIdentifier
        )
    }

    /// A service answer with one route and no alternatives.
    private static func answer(
        _ route: NavigationRouteV1,
        surfaces: RouteSurfaceBreakdownV1? = nil
    ) -> BicycleRouteServiceOutcomeV1 {
        .routes([BicycleRouteOptionV1(route: route, surfaces: surfaces)])
    }

    @MainActor
    private final class FakeBicycleRoutes: BicycleRouteServicing {
        var queries: [BicycleRouteQueryV1] = []
        var answers: [CheckedContinuation<BicycleRouteServiceOutcomeV1, Never>] = []
        var cancels = 0

        func route(for query: BicycleRouteQueryV1) async -> BicycleRouteServiceOutcomeV1 {
            queries.append(query)
            return await withCheckedContinuation { answers.append($0) }
        }

        func cancel() { cancels += 1 }
    }

    /// Road, Gravel, Everyday and Mountain legs come from Bicino's bicycle route service
    /// and save as a phone-only Bicino route.
    static func multiStopBicycleRouteService() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let service = FakeBicycleRoutes()
        let planner = MultiStopRoutePlanner(
            directionsFactory: f.factory.makeTask, bicycleRoutes: service, now: { f.now }
        )
        var request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        request.bicycleProfile = .road
        planner.plan(request)
        check(pump { service.queries.count == 1 } && f.factory.tasks.isEmpty &&
            service.queries[0].origin == Stops.home.wgs84Coordinate &&
            service.queries[0].destination == Stops.bakery.wgs84Coordinate &&
            service.queries[0].profile == .road && service.queries[0].originLabel == "Home" &&
            service.queries[0].destinationLabel == "Bakery",
            "A Road route asks the bicycle service for its first leg, not Apple Maps")
        service.answers[0].resume(returning: answer(try serviceLeg(service.queries[0], via: Stops.canalPoint)))
        check(pump { service.queries.count == 2 } &&
            service.queries[1].origin == Stops.bakery.wgs84Coordinate &&
            service.queries[1].destination == Stops.office.wgs84Coordinate,
            "Each leg is one request between its two stops")
        service.answers[1].resume(returning: answer(try serviceLeg(service.queries[1], via: Stops.stationPoint)))
        guard pump(until: { planner.readyPlan != nil }), let plan = planner.readyPlan else {
            preconditionFailure("Expected a Bicino plan")
        }
        check(plan.usesBicycleRouteService && plan.bicycleProfileNotice == nil && plan.legs.count == 2 &&
            plan.route.provider == RouteProviderPolicyV1.valhallaDetour &&
            plan.route.steps.map(\.instruction).contains("Arrive at Bakery") &&
            plan.route.steps.last?.maneuver == .arrive && plan.route.destination.label == "Office" &&
            plan.draft.archive.route.provider == RouteProviderPolicyV1.valhallaSavedOnPhone,
            "The legs join into one Bicino route that saves phone-only")

        let saved = try f.library.saveOffline(plan.draft, name: "Road loop")
        let reloaded = f.makeLibrary()
        let archive = try reloaded.offlineArchive(for: saved.summary)
        check(saved.summary.providerID == "bicino.valhalla" && archive.route.provider == RouteProviderPolicyV1.valhallaSavedOnPhone &&
            archive.route.provider.attribution == "© OpenStreetMap contributors",
            "A saved Bicino route reloads with its OpenStreetMap attribution")
        check((try? archive.encoded(purpose: .watchTransfer, now: f.now)) == nil,
            "A saved Bicino route stays on the iPhone")
        let policy = RouteProviderPolicyV1.valhallaSavedOnPhone
        check(RouteProviderPolicyV1.allowsDurableStorage(policy) && RouteProviderPolicyV1.hasConsistentKnownPolicy(policy) &&
            RouteProviderPolicyV1.bicycleDetourRouteSource(policy) == "valhalla" &&
            RouteProviderPolicyV1.routeElevationServiceSource(policy) == "saved" &&
            !RouteProviderPolicyV1.allowsSocialSharing(policy) &&
            !RouteProviderPolicyV1.allowsDurableStorage(RouteProviderPolicyV1.valhallaDetour),
            "Saved Bicino routes get detours and elevation but are not shared; unsaved legs are never stored")

        planner.cancel()
        planner.plan(request)
        check(planner.readyPlan?.route.points == plan.route.points && service.queries.count == 2,
            "Planning the same stops again reuses both legs")
        request.bicycleProfile = .gravel
        planner.plan(request)
        check(pump { service.queries.count == 3 } && service.queries[2].profile == .gravel,
            "Another profile asks again")
        planner.cancel()
        check(service.cancels >= 1 && Stops.isIdle(planner), "Cancelling stops the service request")
        service.answers[2].resume(returning: answer(try serviceLeg(service.queries[2], via: Stops.canalPoint)))
        _ = pump(timeout: 0.2) { false }
        check(Stops.isIdle(planner), "A late answer after cancelling changes nothing")
    }

    /// No Bicino route, or no service, sends the whole plan to Apple Maps;
    /// a transient failure offers Try Again instead.
    static func multiStopBicycleRouteFallbacks() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let service = FakeBicycleRoutes()
        let planner = MultiStopRoutePlanner(
            directionsFactory: f.factory.makeTask, bicycleRoutes: service, now: { f.now }
        )
        var request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        request.bicycleProfile = .everyday
        planner.plan(request)
        _ = pump { service.queries.count == 1 }
        service.answers[0].resume(returning: answer(try serviceLeg(service.queries[0], via: Stops.canalPoint)))
        _ = pump { service.queries.count == 2 }
        service.answers[1].resume(returning: .noBicycleRoute)
        check(pump { f.factory.tasks.count == 1 } &&
            Stops.endpoints(f.factory.tasks[0]) == [Stops.home.mapCoordinate, Stops.bakery.mapCoordinate] &&
            f.factory.tasks[0].request.transportType == RouteTransportTypes.cycling,
            "One leg without a Bicino route recalculates the whole plan with Apple Maps cycling")
        f.factory.tasks[0].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[1].succeed(with: [Stops.bakeryToOffice])
        guard let fallback = planner.readyPlan else { preconditionFailure("Expected an Apple Maps plan") }
        check(!fallback.usesBicycleRouteService && fallback.route.provider == RouteProviderPolicyV1.mapKit &&
            fallback.draft.archive.route.provider == RouteProviderPolicyV1.mapKitSavedOnPhone &&
            fallback.bicycleProfileNotice == "Everyday routing isn't available here, so this route uses Apple Maps cycling directions.",
            "The Apple Maps plan says the bike type was not applied and never mixes providers")

        let notOffered = Stops.request([Stops.home, Stops.office])
        var notOfferedRequest = notOffered
        notOfferedRequest.bicycleProfile = .road
        planner.plan(notOfferedRequest)
        _ = pump { service.queries.count == 3 }
        service.answers[2].resume(returning: .notOffered)
        check(pump { f.factory.tasks.count == 3 }, "A server without bicycle routes falls back to Apple Maps")
        f.factory.tasks[2].succeed(with: [Stops.homeToOffice])
        check(planner.readyPlan?.bicycleProfileNotice ==
            "Road routing isn't available right now, so this route uses Apple Maps cycling directions.",
            "The notice says the service is unavailable")

        var broken = Stops.request([Stops.office, Stops.bakery])
        broken.bicycleProfile = .road
        planner.plan(broken)
        _ = pump { service.queries.count == 4 }
        service.answers[3].resume(returning: .failed)
        check(pump { f.factory.tasks.count == 4 } &&
            Stops.endpoints(f.factory.tasks[3]) == [Stops.office.mapCoordinate, Stops.bakery.mapCoordinate],
            "An unusable service answer still gives a bike route from Apple Maps")
        f.factory.tasks[3].succeed(with: [Stops.officeToBakery])
        check(planner.readyPlan?.bicycleProfileNotice ==
            "Road routing isn't available right now, so this route uses Apple Maps cycling directions.",
            "The fallback says the profile was not applied")

        var gravel = Stops.request([Stops.home, Stops.office])
        gravel.bicycleProfile = .gravel
        planner.plan(gravel)
        _ = pump { service.queries.count == 5 }
        service.answers[4].resume(returning: .offline)
        check(pump { planner.failure != nil } && planner.failure?.legIndex == 0 &&
            planner.failure?.message == "Bicino's route service could not be reached. Check your connection, then try again." &&
            f.factory.tasks.count == 4,
            "Offline stops with Try Again rather than switching provider")
        planner.retry()
        check(pump { service.queries.count == 6 }, "Try Again asks the service again")
        service.answers[5].resume(returning: .busy(retryAfterSeconds: 5))
        check(pump { planner.failure?.message == "Bicino's route service is busy. Wait a moment, then try again." },
            "A busy service asks the rider to wait")
        planner.retry()
        _ = pump { service.queries.count == 7 }
        service.answers[6].resume(returning: answer(try serviceLeg(service.queries[6], via: Stops.canalPoint)))
        check(pump { planner.readyPlan?.usesBicycleRouteService == true }, "A retried leg completes the Bicino plan")

        let far = Stops.place("Cambridge", CLLocationCoordinate2D(latitude: 52.205, longitude: 0.1218))
        let york = Stops.place("York", CLLocationCoordinate2D(latitude: 53.96, longitude: -1.08))
        var long = Stops.request([far, york])
        long.bicycleProfile = .road
        let queriesBefore = service.queries.count
        planner.plan(long)
        check(f.factory.tasks.count == 5 && service.queries.count == queriesBefore,
            "A leg longer than the service accepts goes to Apple Maps without asking it")
        let line = (0...400).map { step -> CLLocationCoordinate2D in
            let fraction = Double(step) / 400
            return CLLocationCoordinate2D(
                latitude: far.clCoordinate.latitude + (york.clCoordinate.latitude - far.clCoordinate.latitude) * fraction,
                longitude: far.clCoordinate.longitude + (york.clCoordinate.longitude - far.clCoordinate.longitude) * fraction
            )
        }
        f.factory.tasks[4].succeed(with: [TestRoute(steps: [
            TestRouteStep(instructions: "", coordinates: [line[0]]),
            TestRouteStep(instructions: "Continue north", coordinates: Array(line[0...399])),
            TestRouteStep(instructions: "Arrive at the destination", coordinates: Array(line[399...400]))
        ], coordinates: line, expectedTravelTime: 30_000)])
        check(planner.readyPlan?.bicycleProfileNotice ==
            "A leg is longer than 150 km, so this route uses Apple Maps cycling directions.",
            "The notice names the long leg")

        // BRS-1: a cancellation the planner did not ask for still ends.
        var homeward = Stops.request([Stops.bakery, Stops.home])
        homeward.bicycleProfile = .everyday
        let tasksBefore = f.factory.tasks.count
        planner.plan(homeward)
        _ = pump { service.queries.count == queriesBefore + 1 }
        service.answers[queriesBefore].resume(returning: .cancelled)
        check(pump { f.factory.tasks.count == tasksBefore + 1 } &&
            Stops.endpoints(f.factory.tasks[tasksBefore]) == [Stops.bakery.mapCoordinate, Stops.home.mapCoordinate],
            "A cancellation the planner did not request falls back to Apple Maps instead of calculating forever")
        f.factory.tasks[tasksBefore].succeed(with: [Stops.leg(Stops.bakeryPoint, via: Stops.canalPoint,
            to: Stops.homePoint, turn: "Turn left onto Canal Street", travelTime: 120)])
        check(planner.readyPlan?.bicycleProfileNotice ==
            "Everyday routing isn't available right now, so this route uses Apple Maps cycling directions.",
            "That fallback says the service is unavailable")

        // BRS-2: a transient fallback is not remembered by the next plan.
        let drive = MultiStopRouteRequest(places: [Stops.home, Stops.office], transportType: .automobile)
        planner.plan(drive)
        planner.plan(homeward)
        check(pump { service.queries.count == queriesBefore + 2 },
            "Planning that route again after a transient failure asks the service again")
        service.answers[queriesBefore + 1].resume(returning: answer(
            try serviceLeg(service.queries[queriesBefore + 1], via: Stops.canalPoint)
        ))
        check(pump { planner.readyPlan?.usesBicycleRouteService == true },
            "A recovered service gives the Bicino route")

        var noRoute = Stops.request([Stops.office, Stops.home])
        noRoute.bicycleProfile = .everyday
        let tasksBeforeNoRoute = f.factory.tasks.count
        planner.plan(noRoute)
        _ = pump { service.queries.count == queriesBefore + 3 }
        service.answers[queriesBefore + 2].resume(returning: .noBicycleRoute)
        check(pump { f.factory.tasks.count == tasksBeforeNoRoute + 1 }, "No Bicino route falls back to Apple Maps")
        f.factory.tasks[tasksBeforeNoRoute].succeed(with: [Stops.leg(Stops.officePoint, via: Stops.stationPoint,
            to: Stops.homePoint, turn: "Turn right onto Station Road", travelTime: 180)])
        check(planner.readyPlan?.usesBicycleRouteService == false, "The fallback plan comes from Apple Maps")
        planner.plan(drive)
        planner.plan(noRoute)
        check(planner.readyPlan?.usesBicycleRouteService == false && service.queries.count == queriesBefore + 3,
            "A route without a Bicino route stays on Apple Maps without asking again")
        planner.cancel()
        planner.plan(noRoute)
        check(pump { service.queries.count == queriesBefore + 4 },
            "A new session asks again even for a route that had none")
        planner.cancel()

        let withoutService = f.makePlanner()
        var profileOnly = Stops.request([Stops.home, Stops.office])
        profileOnly.bicycleProfile = .road
        let tasksBeforeWithoutService = f.factory.tasks.count
        withoutService.plan(profileOnly)
        check(f.factory.tasks.count == tasksBeforeWithoutService + 1,
            "Without a configured service a bike profile uses Apple Maps")
    }

    /// The bicycle route endpoint's request and answers.
    static func multiStopBicycleRouteDecoding() throws {
        let query = BicycleRouteQueryV1(
            origin: RouteCoordinateV1(latitude: 25.2066, longitude: 55.2692),
            destination: RouteCoordinateV1(latitude: 25.2258, longitude: 55.2631),
            originLabel: "Home", destinationLabel: "Office", profile: .gravel, localeIdentifier: "en_AE@calendar=gregorian"
        )
        let request = BicycleRouteServiceRequestV1(
            origin: query.origin, destination: query.destination, profile: query.profile,
            localeIdentifier: query.localeIdentifier,
            requestID: UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = String(data: try encoder.encode(request), encoding: .utf8)
        check(encoded == #"{"destination":{"latitudeE6":25225800,"longitudeE6":55263100},"locale":"en-AE","origin":{"latitudeE6":25206600,"longitudeE6":55269200},"profile":"gravel","requestId":"6f9619ff-8b86-d011-b42d-00c04fc964ff","schema":"bicino-bicycle-route-request-v1"}"#,
            "The request carries the two leg ends, the profile and the locale only")

        func response(
            status: Int = 200,
            body: [String: Any]? = nil,
            cacheControl: String? = "private, no-store",
            retryAfter: String? = nil
        ) throws -> BicycleDetourHTTPResponseV1 {
            BicycleDetourHTTPResponseV1(
                statusCode: status, cacheControl: cacheControl, contentType: "application/json; charset=utf-8",
                retryAfter: retryAfter, body: try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            )
        }
        func ready(profile: String) throws -> [String: Any] {
            let route = serviceRoute(
                CLLocationCoordinate2D(latitude: 25.2066, longitude: 55.2692),
                via: CLLocationCoordinate2D(latitude: 25.2160, longitude: 55.2692),
                to: CLLocationCoordinate2D(latitude: 25.2258, longitude: 55.2631)
            )
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(route)) as! [String: Any]
            object["profile"] = profile
            return ["schema": BicycleRouteServiceContractV1.responseSchema, "status": "ready",
                    "route": object, "reason": NSNull()]
        }
        func unavailable(_ reason: String) -> [String: Any] {
            ["schema": BicycleRouteServiceContractV1.responseSchema, "status": "unavailable",
             "route": NSNull(), "reason": reason]
        }
        guard case .routes(let routes) = BicycleRouteServiceDecoderV1.outcome(
            for: try response(body: try ready(profile: "gravel")), query: query
        ), routes.count == 1, let route = routes.first?.route else { preconditionFailure("Expected a decoded route") }
        check(route.source.label == "Home" && route.destination.label == "Office" &&
            route.provider == RouteProviderPolicyV1.valhallaDetour && route.transportType == .cycling &&
            route.steps.last?.maneuver == .arrive,
            "A ready answer becomes a leg between its stops")
        check(BicycleRouteServiceDecoderV1.outcome(for: try response(body: try ready(profile: "road")), query: query) == .failed,
            "An answer for another profile is refused")
        check(BicycleRouteServiceDecoderV1.outcome(
            for: try response(body: try ready(profile: "gravel"), cacheControl: "max-age=60"), query: query) == .failed,
            "A cacheable answer is refused")
        func decode(_ response: BicycleDetourHTTPResponseV1) -> BicycleRouteServiceOutcomeV1 {
            BicycleRouteServiceDecoderV1.outcome(for: response, query: query)
        }
        let noRoute = decode(try response(body: unavailable("no_bicycle_route")))
        let tooLong = decode(try response(body: unavailable("request_too_long")))
        let disabled = decode(try response(body: unavailable("service_disabled")))
        let missing = decode(try response(status: 404))
        check(noRoute == .noBicycleRoute && tooLong == .noBicycleRoute && disabled == .notOffered && missing == .notOffered,
            "No route and a missing or disabled service are told apart")
        let limited = decode(try response(status: 429, retryAfter: "7"))
        let busy = decode(try response(status: 503))
        let refused = decode(try response(status: 400))
        check(limited == .busy(retryAfterSeconds: 7) && busy == .busy(retryAfterSeconds: nil) && refused == .failed,
            "Rate limits and busy servers are retryable; a refused request is a failure")

        final class Transport: BicycleRouteServiceTransporting {
            var result: Result<BicycleDetourHTTPResponseV1, Error>
            init(_ result: Result<BicycleDetourHTTPResponseV1, Error>) { self.result = result }
            func post(_ request: BicycleRouteServiceRequestV1) async throws -> BicycleDetourHTTPResponseV1 {
                try result.get()
            }
        }
        final class Outcomes { var values: [BicycleRouteServiceOutcomeV1] = [] }
        let outcomes = Outcomes()
        let offline = BicinoBicycleRouteService(transport: Transport(.failure(URLError(.notConnectedToInternet))))
        let readyService = BicinoBicycleRouteService(transport: Transport(.success(try response(body: try ready(profile: "gravel")))))
        Task { @MainActor in
            outcomes.values.append(await offline.route(for: query))
            outcomes.values.append(await readyService.route(for: query))
        }
        check(pump { outcomes.values.count == 2 } && outcomes.values[0] == .offline &&
            { if case .routes = outcomes.values[1] { return true }; return false }() &&
            readyService.lastRequest?.profile == "gravel",
            "The service maps a lost connection to offline and decodes a ready answer")

        // A graded graph's elevation credits are kept for Settings, while the
        // provider attribution a route is checked against stays OpenStreetMap's.
        let suite = "BicycleRoutingElevationCreditsTests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        func stored() -> [String] { BicycleRoutingElevationCreditsV1.stored(defaults: defaults) }
        func record(_ answer: BicycleDetourHTTPResponseV1) {
            BicycleRoutingElevationCreditsV1.record(from: answer, defaults: defaults)
        }
        let credits = ["Map services and data available from U.S. Geological Survey, National Geospatial Program.",
                       "Bicino is not endorsed by the Copernicus DEM provider or programme."]
        var graded = try ready(profile: "gravel")
        graded["elevationAttribution"] = credits
        check({ if case .routes = decode(try! response(body: graded)) { return true }; return false }(),
            "A route with elevation credits still decodes")
        record(try response(body: try ready(profile: "gravel")))
        check(stored().isEmpty, "Nothing is listed before a graded graph answered")
        record(try response(body: graded))
        check(stored() == credits, "A graded answer's credits are kept")
        var other = graded
        other["elevationAttribution"] = ["Other credit"]
        var malformed = graded
        malformed["elevationAttribution"] = ["Good", "  "]
        var unavailableWithCredits = unavailable("no_bicycle_route")
        unavailableWithCredits["elevationAttribution"] = ["Other credit"]
        record(try response(body: try ready(profile: "gravel")))
        record(try response(body: malformed))
        record(try response(status: 503, body: other))
        record(try response(body: unavailableWithCredits))
        check(stored() == credits,
            "Answers without credits, malformed credits and failed answers leave the kept credits")
        var detour = other
        detour["schema"] = BicycleDetourServiceContractV1.responseSchema
        record(try response(body: detour))
        check(stored() == ["Other credit"], "A detour answer's credits replace them")
        let client = try String(
            contentsOfFile: "ios-app/BikeComputer/BikeComputer/Services/BicycleDetourClient.swift", encoding: .utf8)
        let settings = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift", encoding: .utf8)
        check(client.contains("BicycleRoutingElevationCreditsV1.record(from: response)") &&
            settings.contains("bikeRouteElevationCredits = BicycleRoutingElevationCreditsV1.stored()") &&
            settings.contains("Label(\"Elevation data for bike routes\", systemImage: \"mountain.2\")"),
            "Route and detour answers record the credits and Settings lists them")
    }

    /// The service says which maneuvers are walked or a ferry. The rider is
    /// told where a walk begins, the panel says how much of the plan is not
    /// ridden, and the map marks those stretches.
    static func multiStopRouteWalksAndFerries() throws {
        let query = BicycleRouteQueryV1(
            origin: RouteCoordinateV1(latitude: 38.7061, longitude: -9.1445),
            destination: RouteCoordinateV1(latitude: 38.6880, longitude: -9.1470),
            originLabel: "Cais do Sodré", destinationLabel: "Cacilhas", profile: .everyday, localeIdentifier: "en_PT",
            alternatives: 2, surfaces: true
        )
        typealias Maneuver = BicycleDetourServiceResponseV1.Maneuver
        func maneuver(_ type: Int, _ text: String, _ begin: Int, _ end: Int, _ meters: Double,
                      mode: String? = nil) -> Maneuver {
            Maneuver(type: type, instruction: text, beginShapeIndex: begin, endShapeIndex: end,
                     lengthMeters: meters, timeSeconds: meters / 4, bearingBefore: nil, bearingAfter: nil, mode: mode)
        }
        let provider = BicycleDetourServiceResponseV1.Provider(
            id: RouteProviderPolicyV1.valhallaDetour.providerID,
            attribution: RouteProviderPolicyV1.valhallaDetour.attribution
        )
        // Each expression here is kept small and typed: CI's compiler gave up
        // on the first version of this test.
        func shape(points: Int) -> [[Int32]] {
            var shape: [[Int32]] = []
            for index in 0..<points {
                let latitude: Int32 = 38_706_100 - Int32(index) * 3_000
                let longitude: Int32 = -9_144_500 - Int32(index) * 400
                shape.append([latitude, longitude])
            }
            return shape
        }
        func routeObject(_ maneuvers: [Maneuver], points: Int) throws -> [String: Any] {
            let route = BicycleDetourServiceResponseV1.Route(
                provider: provider,
                travelMode: "bicycle",
                distanceMeters: 2_267,
                durationSeconds: 1_300,
                pointsE6: shape(points: points),
                maneuvers: maneuvers
            )
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(route)) as! [String: Any]
            object["profile"] = "everyday"
            return object
        }
        func options(_ maneuvers: [Maneuver], points: Int) throws -> [BicycleRouteOptionV1] {
            let object: [String: Any] = try routeObject(maneuvers, points: points)
            let body: [String: Any] = ["schema": BicycleRouteServiceContractV1.responseSchema, "status": "ready",
                                       "reason": NSNull(), "route": object]
            let http = BicycleDetourHTTPResponseV1(
                statusCode: 200, cacheControl: "private, no-store", contentType: "application/json",
                retryAfter: nil, body: try JSONSerialization.data(withJSONObject: body)
            )
            guard case .routes(let options) = BicycleRouteServiceDecoderV1.outcome(for: http, query: query) else {
                preconditionFailure("Expected routes")
            }
            return options
        }

        // The pier at Cais do Sodré (two walked maneuvers, 140 m), the ferry,
        // and 25 m off the boat.
        let lisbon = try options([
            maneuver(2, "Bike east on Avenida 24 de Julho.", 0, 1, 110),
            maneuver(15, "Turn left onto the walkway.", 1, 2, 60, mode: "walk"),
            maneuver(10, "Turn right onto the walkway.", 2, 3, 80, mode: "walk"),
            maneuver(28, "Take the Cacilhas – Cais do Sodré Ferry.", 3, 4, 1_842, mode: "ferry"),
            maneuver(29, "Walk south on the walkway.", 4, 5, 25, mode: "walk"),
            maneuver(15, "Turn left onto Rua do Ginjal.", 5, 6, 150),
            maneuver(5, "Your destination is on the right.", 6, 6, 0)
        ], points: 7)[0]
        let lisbonKinds: [RouteStretchV1.Kind] = lisbon.stretches.map(\.kind)
        let lisbonMeters: [Double] = lisbon.stretches.map(\.meters)
        let pierPoints: [RouteCoordinateV1] = Array(lisbon.route.points[1...3])
        let crossingPoints: [RouteCoordinateV1] = Array(lisbon.route.points[3...4])
        check(lisbonKinds == [RouteStretchV1.Kind.walk, RouteStretchV1.Kind.ferry] && lisbonMeters == [140, 1_842],
            "Back to back walked maneuvers are one stretch; a 25 m walk is not marked")
        check(lisbon.stretches.count == 2 && lisbon.stretches[0].points == pierPoints &&
            lisbon.stretches[1].points == crossingPoints,
            "A stretch carries its own points")
        func walkNotice(_ meters: Double) -> String {
            NavigationInstructionWriterV1.walkNotice(meters: meters, in: .english, usesMetricSystem: true)
        }
        let lisbonSteps: [String] = lisbon.route.steps.map(\.instruction)
        // The steps are data; their English is written from the templates.
        // "the walkway" is not a street name. The ferry's name and the walk
        // off it, south, are read from the service's sentences.
        let expectedLisbonSteps: [String] = [
            "Turn left. " + walkNotice(140),
            "Turn right",
            "Take the ferry (Cacilhas – Cais do Sodré Ferry)",
            "Walk your bike south",
            "Turn left onto Rua do Ginjal",
            "Your destination is on the right"
        ]
        let lisbonTurns: [NavigationTurnV1?] = lisbon.route.steps.map(\.resolvedTurn)
        let expectedLisbonTurns: [NavigationTurnV1?] = [
            NavigationTurnV1(kind: .left, walkAfterMeters: 140),
            NavigationTurnV1(kind: .right),
            NavigationTurnV1(kind: .ferry, street: "Cacilhas – Cais do Sodré Ferry"),
            NavigationTurnV1(kind: .walk, heading: .south),
            NavigationTurnV1(kind: .left, street: "Rua do Ginjal"),
            NavigationTurnV1(kind: .arriveRight)
        ]
        check(lisbonTurns == expectedLisbonTurns, "Each step keeps its turn as data: \(lisbonTurns)")
        check(lisbonSteps == expectedLisbonSteps,
            "The rider is told to walk where the walk begins, once: \(lisbonSteps)")

        // A leg that starts on foot has no earlier step to say so.
        let florence = try options([
            maneuver(2, "Walk northeast on Piazza dei Pitti.", 0, 1, 87, mode: "walk"),
            maneuver(15, "Turn left to stay on Piazza dei Pitti.", 1, 2, 77, mode: "walk"),
            maneuver(10, "Turn right.", 2, 3, 248),
            maneuver(8, "Continue on Ponte Vecchio.", 3, 4, 102, mode: "walk"),
            maneuver(10, "Turn right onto Via Lambertesca.", 4, 5, 300),
            maneuver(5, "Your destination is on the right.", 5, 5, 0)
        ], points: 6)[0]
        let florenceSteps: [String] = florence.route.steps.map(\.instruction)
        let expectedFlorenceSteps: [String] = [
            walkNotice(164) + ". Turn left to stay on Piazza dei Pitti",
            "Turn right",
            "Continue onto Ponte Vecchio. " + walkNotice(102),
            "Turn right onto Via Lambertesca",
            "Your destination is on the right"
        ]
        let florenceMeters: [Double] = florence.stretches.map(\.meters)
        check(florenceSteps == expectedFlorenceSteps && florenceMeters == [164, 102],
            "A route that starts on foot opens with the walk: \(florenceSteps)")

        // A route ridden all the way, a service that sends no modes and a
        // detour add no walk notice.
        let ridden = try options([
            maneuver(2, "Bike north.", 0, 1, 110),
            maneuver(10, "Turn right onto Canal Street.", 1, 2, 150),
            maneuver(4, "You have arrived at your destination.", 2, 2, 0)
        ], points: 3)[0]
        let riddenSteps: [String] = ridden.route.steps.map(\.instruction)
        let expectedRiddenSteps: [String] = ["Turn right onto Canal Street", "Arrive at the destination"]
        check(ridden.stretches.isEmpty && riddenSteps == expectedRiddenSteps,
            "A ridden route has no stretches and no added words")
        let detourManeuvers: [Maneuver] = [
            maneuver(2, "Bike north.", 0, 1, 110),
            maneuver(10, "Turn right onto the walkway.", 1, 2, 150, mode: "walk"),
            maneuver(4, "You have arrived at your destination.", 2, 2, 0)
        ]
        let detourRoute = BicycleDetourServiceResponseV1.Route(
            provider: provider,
            travelMode: "bicycle",
            distanceMeters: 260,
            durationSeconds: 70,
            pointsE6: shape(points: 3),
            maneuvers: detourManeuvers
        )
        let detour: NavigationRouteV1 = try BicycleDetourServiceConversionV1.route(
            from: detourRoute,
            localeIdentifier: "en_PT"
        )
        check(detour.steps.first?.instruction == "Turn right" && detour.steps.first?.resolvedTurn.walkAfterMeters == nil,
            "The detour conversion adds no walk notice unless asked")

        // Lengths read in the rider's units.
        let english = Locale(identifier: "en_US")
        func length(_ meters: Double, metric: Bool) -> String {
            RouteStretchFormat.length(meters, usesMetricSystem: metric, locale: english)
        }
        let metricLengths: [String] = [102, 164, 994, 996, 1_842].map { length($0, metric: true) }
        let milesLengths: [String] = [140, 1_842].map { length($0, metric: false) }
        check(metricLengths == ["100 m", "160 m", "990 m", "1.0 km", "1.8 km"],
            "A stretch's length is metres to the nearest ten, then kilometres: \(metricLengths)")
        check(milesLengths == ["450 ft", "1.1 mi"], "Or feet, then miles: \(milesLengths)")
        check(walkNotice(140) == "Walk your bike 140 m", "The notice names the length of the walk")
        check(NavigationInstructionWriterV1.walkNotice(meters: 1_842, in: .german, usesMetricSystem: true) ==
            "Fahrrad 1,8 km schieben", "and is written in the reader's language")
        // The longest step of the two phone legs still fits the bike computer's 63 bytes.
        let onDevice: String = NavigationInstructionWriterV1.sentence(
            for: NavigationTurnV1(kind: .left, street: "Rua do Ginjal", walkAfterMeters: 140),
            in: .english, usesMetricSystem: true
        )
        // NavigationProtocol.instructionMaxBytes, which this host build does not compile.
        check(onDevice.utf8.count <= 63,
            "A named turn and its notice fit the bike computer: \(onDevice.utf8.count) bytes")
        let germanQuery = BicycleRouteQueryV1(
            origin: query.origin, destination: query.destination,
            originLabel: "Cais do Sodré", destinationLabel: "Cacilhas", profile: .everyday, localeIdentifier: "de_DE"
        )
        let germanBody: [String: Any] = [
            "schema": BicycleRouteServiceContractV1.responseSchema, "status": "ready", "reason": NSNull(),
            "route": try routeObject([
                maneuver(2, "Auf Avenida 24 de Julho Richtung Osten fahren.", 0, 1, 110),
                maneuver(15, "Links auf den Gehweg abbiegen.", 1, 2, 140, mode: "walk"),
                maneuver(5, "Das Ziel befindet sich auf der rechten Seite.", 2, 2, 0)
            ], points: 3)
        ]
        let germanAnswer = BicycleDetourHTTPResponseV1(
            statusCode: 200, cacheControl: "private, no-store", contentType: "application/json",
            retryAfter: nil, body: try JSONSerialization.data(withJSONObject: germanBody)
        )
        guard case .routes(let germanOptions) = BicycleRouteServiceDecoderV1.outcome(for: germanAnswer, query: germanQuery),
              let german = germanOptions.first else { preconditionFailure("Expected the German route") }
        let germanSteps: [String] = german.route.steps.map(\.instruction)
        let germanKinds: [RouteStretchV1.Kind] = german.stretches.map(\.kind)
        check(germanSteps == ["Turn left. " + walkNotice(140), "Your destination is on the right"] &&
            germanKinds == [RouteStretchV1.Kind.walk],
            "A leg asked in German keeps its data, not Valhalla's text, and marks the walk: \(germanSteps)")

        // A street too long to keep is dropped; the rider keeps the route.
        let longName: String = "Turn left onto " + String(repeating: "Rua ", count: 220) + "."
        let longRoute = try options([
            maneuver(2, "Bike east.", 0, 1, 110),
            maneuver(15, longName, 1, 2, 140, mode: "walk"),
            maneuver(5, "Your destination is on the right.", 2, 2, 0)
        ], points: 3)
        check(longRoute.count == 1 && longRoute[0].route.steps[0].instruction == "Turn left. " + walkNotice(140) &&
            longRoute[0].stretches.count == 1,
            "The words never cost the rider the route")
        func summary(_ stretches: [RouteStretchV1]) -> String? {
            RouteStretchFormat.summary(of: stretches, usesMetricSystem: true, locale: english)
        }
        let ferry: RouteStretchV1 = lisbon.stretches[1]
        let summaries: [String?] = [
            summary(lisbon.stretches), summary(florence.stretches), summary([ferry]), summary([ferry, ferry]), summary([])
        ]
        let expectedSummaries: [String?] = [
            "Includes 140 m on foot and a 1.8 km ferry.",
            "Includes 270 m on foot.",
            "Includes a 1.8 km ferry.",
            "Includes 2 ferries (3.7 km).",
            nil
        ]
        check(summaries == expectedSummaries,
            "The panel's line adds up the walks and names the ferries: \(summaries)")

        // The plan carries its chosen legs' stretches and follows a picked alternative.
        let f = MultiStopFixture(); defer { f.cleanup() }
        let service = FakeBicycleRoutes()
        let planner = MultiStopRoutePlanner(
            directionsFactory: f.factory.makeTask, bicycleRoutes: service, now: { f.now }
        )
        var request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        request.bicycleProfile = .everyday
        planner.plan(request)
        _ = pump { service.queries.count == 1 }
        let firstMain = try serviceLeg(service.queries[0], via: Stops.canalPoint)
        let firstOther = try serviceLeg(service.queries[0], via: CLLocationCoordinate2D(latitude: 51.5010, longitude: -0.0990))
        let walk = RouteStretchV1(kind: .walk, meters: 140, points: Array(firstMain.points.prefix(2)))
        service.answers[0].resume(returning: .routes([
            BicycleRouteOptionV1(route: firstMain, surfaces: nil, stretches: [walk]),
            BicycleRouteOptionV1(route: firstOther, surfaces: nil)
        ]))
        _ = pump { service.queries.count == 2 }
        let secondMain = try serviceLeg(service.queries[1], via: Stops.stationPoint)
        let crossing = RouteStretchV1(kind: .ferry, meters: 1_842, points: Array(secondMain.points.suffix(2)))
        service.answers[1].resume(returning: .routes([
            BicycleRouteOptionV1(route: secondMain, surfaces: nil, stretches: [crossing])
        ]))
        guard pump(until: { planner.readyPlan != nil }), let plan = planner.readyPlan else {
            preconditionFailure("Expected a plan with stretches")
        }
        check(plan.stretches == [walk, crossing], "A plan lists its legs' walks and ferries in travel order")

        // The save draft keeps them as ranges of the stitched route's points.
        let saved: [SavedRouteStretchV1] = plan.draft.plannedStretches
        let savedKinds: [RouteStretchKindV1] = saved.map(\.kind)
        let savedMeters: [Double] = saved.map(\.meters)
        check(saved.count == 2 && savedKinds == [RouteStretchKindV1.walk, RouteStretchKindV1.ferry] &&
            savedMeters == [140, 1_842], "The draft carries each stretch: \(saved)")
        if saved.count == 2 {
            let walkPoints: [RouteCoordinateV1] = Array(plan.route.points[saved[0].startIndex...saved[0].endIndex])
            let ferryPoints: [RouteCoordinateV1] = Array(plan.route.points[saved[1].startIndex...saved[1].endIndex])
            check(walkPoints == walk.points && ferryPoints == crossing.points &&
                saved[1].endIndex == plan.route.points.count - 1,
                "Each range holds the stretch's own points in the stitched route")
        }
        let plainDraft = try OfflineRouteSaveDraft.plannedRoute(plan.route, createdAt: f.now)
        check(plainDraft.plannedStretches.isEmpty && plainDraft.archive == plan.draft.archive &&
            plainDraft.archive.contentHash == plan.draft.archive.contentHash,
            "The stretches are kept beside the route, never inside its hashed archive")
        let missing = RouteStretchV1(kind: .walk, meters: 80, points: [
            RouteCoordinateV1(latitude: 1, longitude: 1), RouteCoordinateV1(latitude: 1.001, longitude: 1)
        ])
        let located: [SavedRouteStretchV1] = SavedRouteStretchV1.locating([missing, crossing], in: plan.route.points)
        check(located.count == 1 && located.first?.kind == RouteStretchKindV1.ferry,
            "A stretch that is not on the route is left out")

        // Saving keeps them with the route, across a reload.
        let kept = try f.library.saveOffline(plan.draft, name: "Cacilhas by ferry")
        let reloaded = try f.makeLibrary().mapSelection(for: kept.summary)
        check(!kept.alreadySaved && reloaded.plannedStretches == saved &&
            reloaded.route.provider == RouteProviderPolicyV1.valhallaSavedOnPhone,
            "A saved Bicino plan reloads with its walks and ferries")
        let fewer = try OfflineRouteSaveDraft.plannedRoute(plan.route, createdAt: f.now, stretches: [saved[1]])
        let again = try f.library.saveOffline(fewer, name: "Again")
        let newest: [SavedRouteStretchV1] = try f.makeLibrary().mapSelection(for: again.summary).plannedStretches
        check(again.alreadySaved && newest == [saved[1]], "Saving the same plan again keeps the newest stretches")
        let without = try f.library.saveOffline(plainDraft, name: "Again")
        let stillThere: [SavedRouteStretchV1] = try f.library.mapSelection(for: without.summary).plannedStretches
        check(without.alreadySaved && stillThere == [saved[1]],
            "Saving that plan again without stretches leaves the kept ones")

        planner.selectAlternative(routeID: firstOther.id)
        check(planner.readyPlan?.stretches == [crossing] && service.queries.count == 2,
            "Picking a line without the walk drops it, without a request")
        check(planner.readyPlan?.draft.plannedStretches.map(\.kind) == [RouteStretchKindV1.ferry],
            "The draft follows the picked line")

        // The views that show them are not in this host build.
        let panel = try String(
            contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/RouteCreatorPanel.swift", encoding: .utf8)
        let layer = try String(
            contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/RouteCreationMapLayer.swift", encoding: .utf8)
        let map = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/MapView.swift", encoding: .utf8)
        let panelSaysIt: Bool = panel.contains("RouteStretchFormat.summary(of: plan.stretches)")
        let panelPassesThem: Bool = panel.contains("stretches: plan.map { polylines.stretches(of: $0) } ?? []")
        let layerDrawsThem: Bool = layer.contains("mapView.addOverlays(stretches.map(\\.polyline), level: .aboveRoads)")
        let mapStylesThem: Bool = map.contains("if let kind = routeCreationLayer.stretchKind(of: overlay) {")
        check(panelSaysIt && panelPassesThem && layerDrawsThem && mapStylesThem,
            "The panel says how much is not ridden and the map marks those stretches")
    }

    /// Each leg keeps its provider's alternatives; picking one re-stitches the
    /// plan without asking again, and surfaces add up across legs.
    static func multiStopRouteAlternativesAndSurfaces() throws {
        let query = BicycleRouteQueryV1(
            origin: RouteCoordinateV1(latitude: 25.2066, longitude: 55.2692),
            destination: RouteCoordinateV1(latitude: 25.2258, longitude: 55.2631),
            originLabel: "Home", destinationLabel: "Office", profile: .mountain, localeIdentifier: "en_AE",
            alternatives: 2, surfaces: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let asking = BicycleRouteServiceRequestV1(
            origin: query.origin, destination: query.destination, profile: .mountain,
            localeIdentifier: "en_AE", alternatives: 7, surfaces: true,
            requestID: UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        )
        check(String(data: try encoder.encode(asking), encoding: .utf8) == #"{"alternatives":2,"destination":{"latitudeE6":25225800,"longitudeE6":55263100},"locale":"en-AE","origin":{"latitudeE6":25206600,"longitudeE6":55269200},"profile":"mountain","requestId":"6f9619ff-8b86-d011-b42d-00c04fc964ff","schema":"bicino-bicycle-route-request-v1","surfaces":true}"#,
            "Mountain asks for at most two alternatives and the surfaces")

        let origin = CLLocationCoordinate2D(latitude: 25.2066, longitude: 55.2692)
        let destination = CLLocationCoordinate2D(latitude: 25.2258, longitude: 55.2631)
        func routeObject(profile: String, via: CLLocationCoordinate2D, surfaces: Any?) throws -> [String: Any] {
            let route = serviceRoute(origin, via: via, to: destination)
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(route)) as! [String: Any]
            object["profile"] = profile
            if let surfaces { object["surfaces"] = surfaces }
            return object
        }
        let mixed: [String: Any] = ["pavedMeters": 200.0, "gravelMeters": 40.0, "unpavedMeters": 20.0, "unknownMeters": 0.0]
        let body: [String: Any] = [
            "schema": BicycleRouteServiceContractV1.responseSchema, "status": "ready", "reason": NSNull(),
            "route": try routeObject(profile: "mountain", via: CLLocationCoordinate2D(latitude: 25.21, longitude: 55.27),
                                     surfaces: mixed),
            "alternatives": [
                try routeObject(profile: "road", via: CLLocationCoordinate2D(latitude: 25.22, longitude: 55.27),
                                surfaces: mixed),
                ["profile": "mountain", "travelMode": 3],
                try routeObject(profile: "mountain", via: CLLocationCoordinate2D(latitude: 25.21, longitude: 55.26),
                                surfaces: ["pavedMeters": -1.0, "gravelMeters": 0.0, "unpavedMeters": 0.0, "unknownMeters": 0.0])
            ]
        ]
        let http = BicycleDetourHTTPResponseV1(
            statusCode: 200, cacheControl: "private, no-store", contentType: "application/json",
            retryAfter: nil, body: try JSONSerialization.data(withJSONObject: body)
        )
        guard case .routes(let options) = BicycleRouteServiceDecoderV1.outcome(for: http, query: query) else {
            preconditionFailure("Expected routes")
        }
        check(options.count == 2 &&
            options[0].surfaces == RouteSurfaceBreakdownV1(pavedMeters: 200, gravelMeters: 40, unpavedMeters: 20, unknownMeters: 0) &&
            options[1].surfaces == nil && options[0].route.id != options[1].route.id,
            "Another profile's and undecodable alternatives are dropped, and so is a malformed surface breakdown")
        var withoutSurfaces = query
        withoutSurfaces.surfaces = false
        withoutSurfaces.alternatives = 0
        guard case .routes(let plain) = BicycleRouteServiceDecoderV1.outcome(for: http, query: withoutSurfaces) else {
            preconditionFailure("Expected a route")
        }
        check(plain.count == 1 && plain[0].surfaces == nil, "Alternatives and surfaces nobody asked for are ignored")
        var partial = body
        var mainRoute = partial["route"] as! [String: Any]
        mainRoute["surfaces"] = ["pavedMeters": 10.0, "gravelMeters": "a lot"]
        partial["route"] = mainRoute
        let partialHTTP = BicycleDetourHTTPResponseV1(
            statusCode: 200, cacheControl: "private, no-store", contentType: "application/json",
            retryAfter: nil, body: try JSONSerialization.data(withJSONObject: partial)
        )
        guard case .routes(let partialOptions) = BicycleRouteServiceDecoderV1.outcome(for: partialHTTP, query: query) else {
            preconditionFailure("Expected routes despite malformed surfaces")
        }
        check(partialOptions.count == 2 && partialOptions[0].surfaces == nil,
            "A structurally malformed surface breakdown is dropped, not the route")
        check(options[0].surfaces?.summary == "77% paved · 15% gravel · 8% unpaved" &&
            RouteSurfaceBreakdownV1(pavedMeters: 995, gravelMeters: 0, unpavedMeters: 0, unknownMeters: 4).summary ==
                "100% paved · <1% unknown" &&
            RouteSurfaceBreakdownV1.zero.shares.isEmpty,
            "The surface line reads largest share first, unknown last")

        // The planner keeps both service routes and switches between them.
        let f = MultiStopFixture(); defer { f.cleanup() }
        let service = FakeBicycleRoutes()
        let planner = MultiStopRoutePlanner(
            directionsFactory: f.factory.makeTask, bicycleRoutes: service, now: { f.now }
        )
        var request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        request.bicycleProfile = .mountain
        planner.plan(request)
        check(pump { service.queries.count == 1 } && service.queries[0].alternatives == 2 &&
            service.queries[0].surfaces && service.queries[0].profile == .mountain,
            "Each leg asks for two alternatives and the surfaces")
        let firstMain = try serviceLeg(service.queries[0], via: Stops.canalPoint)
        let firstOther = try serviceLeg(service.queries[0], via: CLLocationCoordinate2D(latitude: 51.5010, longitude: -0.0990))
        let paved = RouteSurfaceBreakdownV1(pavedMeters: 260, gravelMeters: 0, unpavedMeters: 0, unknownMeters: 0)
        let rough = RouteSurfaceBreakdownV1(pavedMeters: 60, gravelMeters: 100, unpavedMeters: 100, unknownMeters: 0)
        service.answers[0].resume(returning: .routes([
            BicycleRouteOptionV1(route: firstMain, surfaces: paved),
            BicycleRouteOptionV1(route: firstOther, surfaces: rough)
        ]))
        _ = pump { service.queries.count == 2 }
        let secondMain = try serviceLeg(service.queries[1], via: Stops.stationPoint)
        service.answers[1].resume(returning: answer(secondMain, surfaces: paved))
        guard pump(until: { planner.readyPlan != nil }), let plan = planner.readyPlan else {
            preconditionFailure("Expected a plan with alternatives")
        }
        check(plan.legOptions.map { $0.map(\.id) } == [[firstMain.id, firstOther.id], [secondMain.id]] &&
            plan.selectedOptions == [0, 0] && plan.legs.map(\.id) == [firstMain.id, secondMain.id] &&
            plan.alternatives.map(\.route.id) == [firstOther.id] && plan.alternatives.map(\.leg) == [0] &&
            plan.surfaces == paved + paved,
            "The preferred route is chosen first and the other is offered as an alternative")

        planner.selectAlternative(routeID: firstOther.id)
        guard let switched = planner.readyPlan else { preconditionFailure("Expected the switched plan") }
        check(service.queries.count == 2 && switched.selectedOptions == [1, 0] &&
            switched.legs.map(\.id) == [firstOther.id, secondMain.id] &&
            switched.alternatives.map(\.route.id) == [firstMain.id] &&
            switched.route.points.contains(firstOther.points[1]) && switched.route.id != plan.route.id &&
            switched.draft.archive.route.points == switched.route.points &&
            switched.surfaces == rough + paved,
            "Picking the alternative re-stitches the route, its save draft and its surfaces without a request")
        planner.selectAlternative(routeID: firstOther.id)
        planner.selectAlternative(routeID: UUID())
        check(planner.readyPlan?.route.id == switched.route.id, "Picking the chosen route or an unknown one changes nothing")

        planner.plan(Stops.request([Stops.home, Stops.office]))
        planner.plan(request)
        check(service.queries.count == 2 && planner.readyPlan?.selectedOptions == [1, 0],
            "A leg remembers the picked route while it is cached")

        // Apple Maps legs keep MapKit's alternatives too, fastest first.
        let mapKitPlanner = f.makePlanner()
        let tasksBefore = f.factory.tasks.count
        mapKitPlanner.plan(Stops.request([Stops.home, Stops.office]))
        let slow = Stops.leg(Stops.homePoint, via: Stops.bakeryPoint, to: Stops.officePoint,
                             turn: "Turn right onto Bakery Lane", travelTime: 400)
        f.factory.tasks[tasksBefore].succeed(with: [slow, Stops.homeToOffice, slow, slow])
        guard let mapKitPlan = mapKitPlanner.readyPlan else { preconditionFailure("Expected a MapKit plan") }
        check(f.factory.tasks[tasksBefore].request.requestsAlternateRoutes &&
            mapKitPlan.legOptions[0].count == 3 && mapKitPlan.legs[0].expectedTravelTimeSeconds == 200 &&
            mapKitPlan.surfaces == nil,
            "MapKit legs offer up to three routes, fastest first, without surfaces")
        mapKitPlanner.selectAlternative(routeID: mapKitPlan.legOptions[0][1].id)
        check(mapKitPlanner.readyPlan?.legs[0].expectedTravelTimeSeconds == 400 &&
            mapKitPlanner.readyPlan?.route.provider == RouteProviderPolicyV1.mapKit,
            "A MapKit alternative can be picked the same way")

        // ALT-1: an alternative too big to save never replaces a good plan.
        let tight = f.makePlanner(limits: NavigationRouteLimitsV1(
            maximumPoints: 3, maximumSteps: 2_000, maximumEncodedBytes: 4 * 1_024 * 1_024))
        let tightTasks = f.factory.tasks.count
        tight.plan(Stops.request([Stops.home, Stops.office]))
        let winding = TestRoute(steps: [
            TestRouteStep(instructions: "", coordinates: [Stops.homePoint]),
            TestRouteStep(instructions: "Turn right onto Bakery Lane",
                          coordinates: [Stops.homePoint, Stops.canalPoint, Stops.bakeryPoint, Stops.stationPoint]),
            TestRouteStep(instructions: "Arrive at the destination", coordinates: [Stops.stationPoint, Stops.officePoint])
        ], coordinates: [Stops.homePoint, Stops.canalPoint, Stops.bakeryPoint, Stops.stationPoint, Stops.officePoint],
           expectedTravelTime: 500)
        f.factory.tasks[tightTasks].succeed(with: [Stops.homeToOffice, winding])
        guard let good = tight.readyPlan, good.legOptions[0].count == 2 else {
            preconditionFailure("Expected a plan with an oversized alternative")
        }
        let failure = tight.selectAlternative(routeID: good.legOptions[0][1].id)
        check(failure == .route(message: MultiStopRouteStitchError.tooLong.localizedDescription) &&
            tight.readyPlan?.route.id == good.route.id && tight.readyPlan?.selectedOptions == [0],
            "Picking an alternative too long to save keeps the current plan")
        tight.plan(Stops.request([Stops.office, Stops.home]))
        tight.plan(Stops.request([Stops.home, Stops.office]))
        check(tight.readyPlan?.selectedOptions == [0], "The refused pick is not remembered for the leg")

        let session = RouteCreationSession(planner: tight, defaults: f.defaults)
        session.begin(currentLocation: nil)
        session.selectAlternative(routeID: good.legOptions[0][1].id)
        check(session.notice == nil, "A session only picks routes of its own plan")
        session.end()
    }

    /// Bicino bike legs carry their climb: the plan adds it up over its legs,
    /// follows the picked alternative without a request, and saves it beside
    /// the route. Apple Maps plans have none.
    static func multiStopRouteClimb() throws {
        let query = BicycleRouteQueryV1(
            origin: RouteCoordinateV1(latitude: 25.2066, longitude: 55.2692),
            destination: RouteCoordinateV1(latitude: 25.2258, longitude: 55.2631),
            originLabel: "Home", destinationLabel: "Office", profile: .everyday, localeIdentifier: "en_AE",
            alternatives: 2, surfaces: true
        )
        let origin = CLLocationCoordinate2D(latitude: 25.2066, longitude: 55.2692)
        let destination = CLLocationCoordinate2D(latitude: 25.2258, longitude: 55.2631)
        func routeObject(via: CLLocationCoordinate2D, extras: [String: Any]) throws -> [String: Any] {
            let route = serviceRoute(origin, via: via, to: destination)
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(route)) as! [String: Any]
            object["profile"] = "everyday"
            object.merge(extras) { _, new in new }
            return object
        }
        func options(main: [String: Any], alternatives: [[String: Any]] = []) throws -> [BicycleRouteOptionV1] {
            let body: [String: Any] = [
                "schema": BicycleRouteServiceContractV1.responseSchema, "status": "ready", "reason": NSNull(),
                "route": try routeObject(via: CLLocationCoordinate2D(latitude: 25.21, longitude: 55.27), extras: main),
                "alternatives": try alternatives.enumerated().map { index, extras in
                    try routeObject(via: CLLocationCoordinate2D(latitude: 25.22, longitude: 55.26 + Double(index) / 100),
                                    extras: extras)
                }
            ]
            let http = BicycleDetourHTTPResponseV1(
                statusCode: 200, cacheControl: "private, no-store", contentType: "application/json",
                retryAfter: nil, body: try JSONSerialization.data(withJSONObject: body)
            )
            guard case .routes(let options) = BicycleRouteServiceDecoderV1.outcome(for: http, query: query) else {
                preconditionFailure("Expected routes")
            }
            return options
        }
        let decoded = try options(
            main: ["ascentMeters": 117.8, "descentMeters": 38.1],
            alternatives: [["ascentMeters": 92.9, "descentMeters": 10.6], [:]]
        )
        check(decoded.count == 3 &&
            decoded[0].climb == RouteClimbV1(ascentMeters: 117.8, descentMeters: 38.1) &&
            decoded[1].climb == RouteClimbV1(ascentMeters: 92.9, descentMeters: 10.6) &&
            decoded[2].climb == nil,
            "Each route and alternative decodes its own climb; a route without one has none")
        let malformed: [[String: Any]] = [
            ["ascentMeters": 117.8],
            ["descentMeters": 38.1],
            ["ascentMeters": "a lot", "descentMeters": 38.1],
            ["ascentMeters": -1.0, "descentMeters": 38.1],
            ["ascentMeters": 117.8, "descentMeters": 200_000.0],
            ["ascentMeters": NSNull(), "descentMeters": NSNull()]
        ]
        for extras in malformed {
            let routes = try options(main: extras)
            check(routes.count == 1 && routes[0].climb == nil && routes[0].route.distanceMeters == 260,
                "A malformed climb is dropped, not the route: \(extras.keys.sorted())")
        }
        let english = Locale(identifier: "en_US")
        check(decoded[0].climb?.climbText(usesMetricSystem: true, locale: english) == "118 m climb" &&
            decoded[0].climb?.climbText(usesMetricSystem: false, locale: english) == "386 ft climb",
            "The climb reads in the rider's units")

        // The plan adds the legs' climbs up and follows the picked alternative.
        let f = MultiStopFixture(); defer { f.cleanup() }
        let service = FakeBicycleRoutes()
        let planner = MultiStopRoutePlanner(
            directionsFactory: f.factory.makeTask, bicycleRoutes: service, now: { f.now }
        )
        var request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        request.bicycleProfile = .everyday
        planner.plan(request)
        _ = pump { service.queries.count == 1 }
        let firstMain = try serviceLeg(service.queries[0], via: Stops.canalPoint)
        let firstOther = try serviceLeg(service.queries[0], via: CLLocationCoordinate2D(latitude: 51.5010, longitude: -0.0990))
        let hilly = RouteClimbV1(ascentMeters: 117.8, descentMeters: 38.1)
        let gentle = RouteClimbV1(ascentMeters: 81.8, descentMeters: 0)
        let second = RouteClimbV1(ascentMeters: 12.4, descentMeters: 20)
        service.answers[0].resume(returning: .routes([
            BicycleRouteOptionV1(route: firstMain, surfaces: nil, climb: hilly),
            BicycleRouteOptionV1(route: firstOther, surfaces: nil, climb: gentle)
        ]))
        _ = pump { service.queries.count == 2 }
        let secondMain = try serviceLeg(service.queries[1], via: Stops.stationPoint)
        service.answers[1].resume(returning: .routes([
            BicycleRouteOptionV1(route: secondMain, surfaces: nil, climb: second)
        ]))
        guard pump(until: { planner.readyPlan != nil }), let plan = planner.readyPlan else {
            preconditionFailure("Expected a plan with climbs")
        }
        check(plan.climb == hilly + second && plan.draft.plannedClimb == plan.climb &&
            plan.climb?.climbText(usesMetricSystem: true, locale: english) == "130 m climb",
            "A plan's climb is the sum over its legs, and its save draft carries it")
        let plain = try OfflineRouteSaveDraft.plannedRoute(plan.route, createdAt: f.now)
        check(plain.plannedClimb == nil && plain.archive.contentHash == plan.draft.archive.contentHash &&
            plain.archive == plan.draft.archive,
            "The climb is kept beside the route, never inside its hashed archive")

        planner.selectAlternative(routeID: firstOther.id)
        guard let switched = planner.readyPlan else { preconditionFailure("Expected the switched plan") }
        check(service.queries.count == 2 && switched.legs.map(\.id) == [firstOther.id, secondMain.id] &&
            switched.climb == gentle + second && switched.draft.plannedClimb == gentle + second,
            "Picking the other line shows that line's climb without a request")

        // Saving keeps the climb with the route, across a reload.
        let saved = try f.library.saveOffline(switched.draft, name: "Graça the gentle way")
        let selection = try f.makeLibrary().mapSelection(for: saved.summary)
        check(!saved.alreadySaved && selection.plannedClimb == gentle + second &&
            selection.route.provider == RouteProviderPolicyV1.valhallaSavedOnPhone,
            "A saved Bicino plan reloads with the climb it was planned with")
        let again = try f.library.saveOffline(
            try OfflineRouteSaveDraft.plannedRoute(switched.route, createdAt: f.now, climb: hilly), name: "Again")
        let newestClimb = try f.makeLibrary().mapSelection(for: again.summary).plannedClimb
        check(again.alreadySaved && newestClimb == hilly,
            "Saving the same plan again keeps the newest climb, the one the panel showed")
        let withoutClimb = try f.library.saveOffline(
            try OfflineRouteSaveDraft.plannedRoute(switched.route, createdAt: f.now), name: "Again")
        let keptClimb = try f.library.mapSelection(for: withoutClimb.summary).plannedClimb
        check(withoutClimb.alreadySaved && keptClimb == hilly,
            "Saving that plan again without a climb leaves the kept one")

        // The headline reads distance and climb in the same units.
        let headlineClimb = RouteClimbV1(ascentMeters: 210, descentMeters: 12)
        let metricHeadline = RouteCreatorFormat.details(
            distanceMeters: 7_900, travelTime: 1_740, climb: headlineClimb,
            usesMetricSystem: true, locale: english)
        let milesHeadline = RouteCreatorFormat.details(
            distanceMeters: 7_900, travelTime: 1_740, climb: headlineClimb,
            usesMetricSystem: false, locale: english)
        check(metricHeadline == "7.9 km · 29m · 210 m climb" && milesHeadline == "4.9 mi · 29m · 689 ft climb",
            "The headline is kilometres with metres, or miles with feet: \(metricHeadline) / \(milesHeadline)")
        let plainMetric = RouteCreatorFormat.details(
            distanceMeters: 11_640, travelTime: nil, usesMetricSystem: true, locale: english)
        let plainMiles = RouteCreatorFormat.details(
            distanceMeters: 11_640, travelTime: 4_500, usesMetricSystem: false, locale: english)
        check(plainMetric == "11.6 km" && plainMiles == "7.2 mi · 1h 15m",
            "A plan without a climb shows distance and time only: \(plainMetric) / \(plainMiles)")

        // A plan saved before climbs were kept gets one when saved again.
        planner.selectAlternative(routeID: firstMain.id)
        guard let back = planner.readyPlan else { preconditionFailure("Expected the first plan again") }
        let before = try f.library.saveOffline(
            try OfflineRouteSaveDraft.plannedRoute(back.route, createdAt: f.now), name: "Saved earlier")
        let climbBefore = try f.library.mapSelection(for: before.summary).plannedClimb
        check(!before.alreadySaved && climbBefore == nil, "A plan saved without a climb shows none")
        let after = try f.library.saveOffline(back.draft, name: "Saved earlier")
        let climbAfter = try f.library.mapSelection(for: after.summary).plannedClimb
        check(after.alreadySaved && climbAfter == hilly + second, "Saving that plan again attaches its climb")

        // One leg without a climb leaves the plan without one.
        request = Stops.request([Stops.office, Stops.bakery, Stops.home])
        request.bicycleProfile = .everyday
        planner.plan(request)
        _ = pump { service.queries.count == 3 }
        service.answers[2].resume(returning: .routes([
            BicycleRouteOptionV1(route: try serviceLeg(service.queries[2], via: Stops.stationPoint),
                                 surfaces: nil, climb: hilly)
        ]))
        _ = pump { service.queries.count == 4 }
        service.answers[3].resume(returning: answer(try serviceLeg(service.queries[3], via: Stops.canalPoint)))
        guard pump(until: { planner.readyPlan?.request == request }), let partial = planner.readyPlan else {
            preconditionFailure("Expected a plan with one leg without a climb")
        }
        check(partial.usesBicycleRouteService && partial.climb == nil && partial.draft.plannedClimb == nil,
            "A plan with a leg that has no climb shows none rather than part of it")

        // Walk and an Apple Maps fallback come from Apple Maps: no figure.
        let mapKitPlanner = f.makePlanner()
        let tasksBefore = f.factory.tasks.count
        mapKitPlanner.plan(Stops.request([Stops.home, Stops.office]))
        f.factory.tasks[tasksBefore].succeed(with: [Stops.homeToOffice])
        guard let mapKitPlan = mapKitPlanner.readyPlan else { preconditionFailure("Expected a MapKit plan") }
        let appleDraft = try OfflineRouteSaveDraft.plannedRoute(mapKitPlan.route, createdAt: f.now, climb: hilly)
        check(mapKitPlan.climb == nil && mapKitPlan.draft.plannedClimb == nil && appleDraft.plannedClimb == nil,
            "An Apple Maps plan has no climb, and its save draft refuses one")
        let appleSaved = try f.library.saveOffline(mapKitPlan.draft, name: "Apple way")
        let appleClimb = try f.library.mapSelection(for: appleSaved.summary).plannedClimb
        check(appleClimb == nil, "A saved Apple Maps plan shows no climb")

        let fallbackService = FakeBicycleRoutes()
        let fallbackPlanner = MultiStopRoutePlanner(
            directionsFactory: f.factory.makeTask, bicycleRoutes: fallbackService, now: { f.now }
        )
        var fallback = Stops.request([Stops.home, Stops.office])
        fallback.bicycleProfile = .road
        fallbackPlanner.plan(fallback)
        _ = pump { fallbackService.queries.count == 1 }
        let fallbackTasks = f.factory.tasks.count
        fallbackService.answers[0].resume(returning: .noBicycleRoute)
        _ = pump { f.factory.tasks.count == fallbackTasks + 1 }
        f.factory.tasks[fallbackTasks].succeed(with: [Stops.homeToOffice])
        guard pump(until: { fallbackPlanner.readyPlan != nil }), let fallbackPlan = fallbackPlanner.readyPlan else {
            preconditionFailure("Expected an Apple Maps fallback plan")
        }
        check(!fallbackPlan.usesBicycleRouteService && fallbackPlan.bicycleProfileNotice != nil &&
            fallbackPlan.climb == nil,
            "A Road plan that fell back to Apple Maps shows no climb")

        let creator = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/RouteCreatorPanel.swift", encoding: .utf8)
        check(creator.components(separatedBy: "RouteCreatorFormat.details(").count == 3 &&
            creator.components(separatedBy: "climb: plan.climb").count == 3,
            "The panel shows the plan's climb beside distance and time, expanded and collapsed")
        let expanded = creator.components(separatedBy: "private var expandedContent: some View {").last?
            .components(separatedBy: "private var stopActions: some View {").first ?? ""
        let details = creator.components(separatedBy: "private var routeDetails: some View {").last?
            .components(separatedBy: "private var routeSummary: some View {").first ?? ""
        check(expanded.components(separatedBy: "ScrollView {").last?
                .contains("if pinsTravelModes {\n                travelModePicker") == true &&
            details.contains("if !pinsTravelModes {\n                travelModePicker") &&
            creator.contains("!showsTravelModeMenu && verticalSizeClass != .compact") &&
            creator.contains(".frame(minHeight: isCalculatingRoute ? routeSummaryHeight : nil, alignment: .top)"),
            "The travel-mode segments sit at the panel's fixed bottom edge, a menu and landscape keep them in the scrolling details, and the buttons hold still while a route is calculated")
        let spaced = { (text: String) in text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        check(spaced(creator).contains("SteadySegmentedPicker( selection: $session.travelMode,") &&
            !creator.contains(".pickerStyle(.segmented)"),
            "The travel-mode segments keep a tap while the panel redraws for a route (SteadySegmentedPickerTests)")
        let content = spaced(try String(
            contentsOfFile: "ios-app/BikeComputer/BikeComputer/ContentView.swift", encoding: .utf8))
        check(spaced(expanded).contains("stopsList(height: stopsListHeight) ViewThatFits(in: .vertical) { routeDetails ScrollView { routeDetails }") &&
            spaced(expanded).contains(".frame(idealHeight: verticalSizeClass == .compact ? nil : minimumDetailsHeight)") &&
            spaced(expanded).contains("ScrollView { VStack(alignment: .leading, spacing: 12) { stopsList(height: fullStopsListHeight) routeDetails } }") &&
            creator.contains("ProposedViewSize(width: proposal.width, height: .infinity)"),
            "Where the details have no room below the stops, both scroll together inside the panel")
        check(content.contains("routeCreation.isActive && !coordinator.isNavigating && verticalSizeClass == .compact") &&
            content.contains("if showsSupplementaryMapChrome, !showsRouteCreatorBesideMap { HStack { Spacer() mapControlCluster }") &&
            content.contains("maxHeight: showsRouteCreatorBesideMap ? .infinity : maxHeight,") &&
            content.contains("if showsRouteCreatorBesideMap { Spacer(minLength: 0) if showsSupplementaryMapChrome { mapControlCluster } }") &&
            content.contains("routeCreationLeadingPadding: routeCreationLeadingPadding,"),
            "In landscape the panel stands beside the map buttons instead of under them, and the map fits the route next to it")
    }

    /// Shortest Path keeps the start and destination; the modes are Road,
    /// Gravel, Everyday, Mountain and Walk.
    static func multiStopShortestPathAndTravelModes() throws {
        let canal = Stops.place("Canal", Stops.canalPoint)
        let station = Stops.place("Station", Stops.stationPoint)
        var draft = MultiStopRouteDraft(places: [Stops.home, station, canal, Stops.bakery, Stops.office])
        check(draft.canReorderForShortestPath && draft.reorderForShortestPath() &&
            draft.stops.compactMap(\.place?.label) == ["Home", "Canal", "Bakery", "Station", "Office"],
            "Shortest Path orders the stops between the start and destination by straight-line distance")
        check(!draft.reorderForShortestPath(), "The shortest order is left alone")
        check(!MultiStopRouteDraft(places: [Stops.home, Stops.bakery, Stops.office]).canReorderForShortestPath &&
            !MultiStopRouteDraft(places: [Stops.home, canal, nil, Stops.office]).canReorderForShortestPath,
            "One stop, or a stop without a place, leaves nothing to reorder")

        // Held-Karp agrees with trying every order.
        let points = [(0.0, 0.0), (0.03, 0.01), (0.01, 0.04), (0.05, 0.05), (0.02, 0.02), (0.04, 0.0), (0.06, 0.03)]
            .map { RouteCoordinateV1(latitude: 51.5 + $0.0, longitude: -0.1 + $0.1) }
        func length(_ order: [Int]) -> Double {
            zip(order, order.dropFirst()).reduce(0) { $0 + NavigationGeometryV1.distance(from: points[$1.0], to: points[$1.1]) }
        }
        func permutations(_ items: [Int]) -> [[Int]] {
            guard items.count > 1 else { return [items] }
            return items.flatMap { item in permutations(items.filter { $0 != item }).map { [item] + $0 } }
        }
        let bruteForce = permutations(Array(1..<(points.count - 1))).map { [0] + $0 + [points.count - 1] }
            .map(length).min() ?? .infinity
        guard let order = MultiStopRouteOrdering.shortestOrder(points) else { preconditionFailure("Expected an order") }
        check(order.first == 0 && order.last == points.count - 1 && Set(order) == Set(points.indices) &&
            abs(length(order) - bruteForce) < 0.001,
            "The order is the shortest of all orders")

        let f = MultiStopFixture(); defer { f.cleanup() }
        let session = RouteCreationSession(planner: f.makePlanner(), defaults: f.defaults)
        session.begin(currentLocation: nil)
        // Start, destination, then two stops added before the destination.
        for point in [Stops.homePoint, Stops.officePoint, Stops.stationPoint, Stops.canalPoint] {
            session.addDroppedPin(at: point)
        }
        check(session.canReorderForShortestPath, "Two stops between the ends can be reordered")
        session.reorderForShortestPath()
        check(session.draft.stops.compactMap(\.place?.mapCoordinate) ==
            [Stops.homePoint, Stops.canalPoint, Stops.stationPoint, Stops.officePoint].map {
                RouteCoordinateV1(latitude: $0.latitude, longitude: $0.longitude)
            } && session.notice == nil,
            "Shortest Path reorders the session's stops")
        session.reorderForShortestPath()
        check(session.notice == RouteCreationSession.alreadyShortestNotice, "Pressing it again says the order is already shortest")
        session.end()

        check(RouteCreatorTravelMode.allCases.map(\.title) == ["Road", "Gravel", "Everyday", "Mountain", "Walk"] &&
            RouteCreatorTravelMode.mountain.bicycleProfile == .mountain &&
            RouteCreatorTravelMode.mountain.transportType == RouteTransportTypes.cycling &&
            RouteCreatorTravelMode.walking.bicycleProfile == nil,
            "Drive is gone; Mountain is a bicycle profile")
        f.defaults.set("driving", forKey: RouteCreatorTravelMode.defaultsKey)
        check(RouteCreationSession(planner: f.makePlanner(), defaults: f.defaults).travelMode == .everyday,
            "A remembered Drive becomes Everyday")
    }

    static func multiStopMapRouteCreationLimitsAndSave() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let session = RouteCreationSession(planner: f.makePlanner(), defaults: f.defaults)
        session.begin(currentLocation: nil)
        check(session.draft.stops.allSatisfy { $0.place == nil },
            "Without a location fix the start is chosen like any other stop")
        let startID = session.addDroppedPin(at: Stops.homePoint)
        check(startID == session.draft.stops[0].id, "The first pin fills the empty start")
        for index in 0..<(MultiStopRouteDraft.maximumStops - 1) {
            session.addDroppedPin(at: CLLocationCoordinate2D(
                latitude: 51.51 + Double(index) * 0.002,
                longitude: -0.1
            ))
        }
        check(session.draft.stops.count == MultiStopRouteDraft.maximumStops && session.notice == nil &&
            session.draft.stops.allSatisfy { $0.place != nil },
            "Pins fill the route up to the stop limit")
        check(session.addDroppedPin(at: Stops.officePoint) == nil &&
            session.notice == RouteCreationSession.stopLimitNotice &&
            session.draft.stops.count == MultiStopRouteDraft.maximumStops,
            "At the limit touch and hold adds nothing and says why")
        session.addStopAndSearch()
        check(session.searchingStopID == nil && session.draft.stops.count == MultiStopRouteDraft.maximumStops,
            "Add Stop adds nothing at the limit")
        session.moveStop(id: session.draft.stops[1].id, by: 1)
        check(session.notice == nil, "The next edit clears the notice")

        let store = SavedDestinationStore(defaults: f.defaults)
        let favorite = SavedDestination(name: "Office", coordinate: Stops.officePoint)
        store.addFavorite(favorite)
        guard let office = MultiStopRoutePlace.saved(store.favoriteDestinations[0]) else {
            preconditionFailure("Expected a favorite with coordinates")
        }
        session.begin(currentLocation: fix(Stops.homePoint, at: f.now))
        session.search(forStopID: session.draft.stops[1].id)
        session.choose(office)
        f.factory.tasks.last?.succeed(with: [Stops.homeToOffice])
        guard let draft = session.beginSave() else { preconditionFailure("Expected a savable plan") }
        let result = try f.library.saveOffline(draft, name: "Commute")
        session.finishSave(result, destinationStore: store)
        check(store.favorite(savedRouteID: result.summary.id)?.name == "Office" && !session.isActive &&
            Stops.isIdle(session.planner),
            "Saving a route that ends at a favorite links it to the favorite and ends the session")

        session.begin(currentLocation: fix(Stops.homePoint, at: f.now))
        session.search(forStopID: session.draft.stops[1].id)
        session.choose(office)
        guard let laterDraft = session.beginSave() else { preconditionFailure("Expected a savable plan") }
        session.end()
        f.now = f.now.addingTimeInterval(60)
        let later = try f.library.saveOffline(laterDraft, name: "Commute again")
        session.finishSave(later, destinationStore: store)
        check(store.favorite(savedRouteID: later.summary.id)?.name == "Office" && !session.isActive,
            "A save that completes after the route was replaced still links its favorite")
        let content = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/ContentView.swift", encoding: .utf8)
        check(content.contains("let wasCreating = routeCreation.isActive") &&
            content.contains("if wasCreating {\n                    showCreatedRoute(result)"),
            "Only a save of the route still being created replaces the map with its preview")
    }

    /// Beside Shenzhen, Hong Kong's Apple Maps coordinates also read as
    /// shifted Shenzhen. A route from the rider's own position there keeps to
    /// the rider's side, as direct planning does.
    static func multiStopCurrentLocationBesideBorder() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let rider = RouteCoordinateV1(latitude: 22.52727, longitude: 114.08211)
        guard let start = MultiStopRoutePlace.currentLocation(Stops.fix(rider, at: f.now)) else {
            preconditionFailure("A good fix makes a current-location stop")
        }
        check(RouteCoordinateNormalizationV1.mapKitToWGS84(start.mapCoordinate) != rider,
            "Without the fix, the rider's Apple Maps coordinate reads as Shenzhen")
        let mapStart = CLLocationCoordinate2D(
            latitude: start.mapCoordinate.latitude, longitude: start.mapCoordinate.longitude)
        let viaPoint = CLLocationCoordinate2D(latitude: 22.5150, longitude: 114.1000)
        let stopPoint = CLLocationCoordinate2D(latitude: 22.5011, longitude: 114.1281)
        let planner = f.makePlanner()
        planner.plan(Stops.request([start, Stops.place("Sheung Shui", stopPoint)]))
        f.factory.tasks[0].succeed(with: [Stops.leg(
            mapStart, via: viaPoint, to: stopPoint, turn: "Turn left onto Fanling Highway", travelTime: 600)])
        guard let plan = planner.readyPlan else { preconditionFailure("Expected a ready plan") }
        // MKPolyline's map points round the coordinate in the last digits;
        // the Shenzhen reading lies about 600 m away.
        let first = plan.route.points.first ?? RouteCoordinateV1(latitude: 0, longitude: 0)
        check(start.wgs84Coordinate == rider &&
            abs(first.latitude - rider.latitude) < 1e-7 && abs(first.longitude - rider.longitude) < 1e-7,
            "A route from the rider's position beside the border starts at the rider's own fix")
    }

    static func multiStopOrderingAndStitching() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let planner = f.makePlanner()
        let request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        planner.plan(request)
        check(f.factory.tasks.count == 1 &&
            Stops.endpoints(f.factory.tasks[0]) == [Stops.home.mapCoordinate, Stops.bakery.mapCoordinate],
            "The first leg runs from the start to the first stop")
        check(Stops.progress(planner) == [0, 2] && planner.readyPlan == nil, "Calculation reports its legs while loading")
        f.factory.tasks[0].succeed(with: [Stops.homeToBakery])
        check(f.factory.tasks.count == 2 &&
            Stops.endpoints(f.factory.tasks[1]) == [Stops.bakery.mapCoordinate, Stops.office.mapCoordinate],
            "The next leg starts at the stop the previous leg reached")
        check(Stops.progress(planner) == [1, 2], "Completed legs are counted")
        f.factory.tasks[1].succeed(with: [Stops.bakeryToOffice])
        check(f.factory.tasks.allSatisfy {
            $0.request.transportType == RouteTransportTypes.cycling && $0.request.requestsAlternateRoutes
        }, "Each leg is one MapKit request with the chosen travel mode, asking for alternatives")

        guard let plan = planner.readyPlan else { preconditionFailure("Expected a ready plan") }
        let first = try MapKitRouteAdapter.route(from: Stops.homeToBakery)
        let second = try MapKitRouteAdapter.route(from: Stops.bakeryToOffice)
        let route = plan.route
        check(plan.request == request && plan.legs.count == 2, "The plan belongs to the requested stops")
        check(route.points == first.points + second.points.dropFirst(),
            "Leg geometry is joined in stop order without duplicating the stop vertex")
        check(route.steps.map(\.instruction) == [
            "Start", "Turn right onto Canal Street", "Arrive at Bakery",
            "Continue", "Turn left onto Station Road", "Your destination is on the left"
        ], "Every leg's instructions survive, with the stop announced by name")
        check(route.steps.map(\.maneuver) == [.straight, .right, .straight, .straight, .left, .arrive],
            "Only the final destination keeps an arrival maneuver")
        check(route.steps.map(\.id) == (1...6).map(UInt32.init), "Step IDs are unique across legs")
        check(route.steps.map { [$0.geometryStartIndex, $0.geometryEndIndex] } ==
            [[0, 0], [0, 1], [1, 2], [2, 2], [2, 3], [3, 4]],
            "Step ranges stay contiguous across the stop")
        check(route.points[route.steps[2].geometryEndIndex] == first.points.last,
            "The stop's arrival step ends exactly at the stop")
        check(route.steps.map(\.distanceMeters) == plan.legs.flatMap { $0.steps.map(\.distanceMeters) } &&
            route.distanceMeters == Stops.homeToBakery.distance + Stops.bakeryToOffice.distance &&
            route.expectedTravelTimeSeconds == 270,
            "Step, total distance and travel time are preserved across legs")
        check(route.source.label == "Home" && route.destination.label == "Office" &&
            route.source.coordinate == route.points.first && route.destination.coordinate == route.points.last,
            "Route endpoints are the first and last stops")
        check(route.name == "Home → Office via Bakery", "The default name lists the stop")
        check(route.provider == RouteProviderPolicyV1.mapKit,
            "The preview is still an active-only Apple Maps route")
        check(plan.draft.archive.route.provider == RouteProviderPolicyV1.mapKitSavedOnPhone &&
            plan.draft.id == route.id && plan.draft.archive.route.points == route.points &&
            plan.draft.archive.route.steps == route.steps,
            "Only the typed save draft gets the phone-only scope, with identical content")
        try route.validate()
    }

    static func multiStopDraftEditingAndLimits() throws {
        var draft = MultiStopRouteDraft(start: Stops.home)
        check(draft.stops.count == 2 && draft.role(at: 0) == .start && draft.role(at: 1) == .destination,
            "A new route has a start and a destination")
        check(draft.issue == .missingPlace(index: 1) && draft.request(transportType: RouteTransportTypes.cycling) == nil &&
            draft.message(for: .missingPlace(index: 1)) == "Choose a destination to preview the route.",
            "Calculation waits for a destination")
        guard let stopID = draft.addStop() else { preconditionFailure("Expected an added stop") }
        draft.setPlace(Stops.office, forStopID: draft.stops[2].id)
        check(draft.stops[1].id == stopID && draft.stops[1].place == nil && draft.stops[2].place == Stops.office,
            "A new stop is inserted before the destination")
        check(draft.issue == .missingPlace(index: 1) &&
            draft.message(for: .missingPlace(index: 1)).contains("Stop 1"),
            "An empty stop must be chosen or removed")
        draft.setPlace(Stops.place("Gate", Stops.homePoint), forStopID: stopID)
        check(draft.issue == .repeatedPlace(index: 1) &&
            draft.message(for: .repeatedPlace(index: 1)) ==
                "Stop 1 is the same place as the start. Choose a different place or remove one of them.",
            "Consecutive stops at the same place are rejected before any request")
        draft.setPlace(Stops.bakery, forStopID: stopID)
        check(draft.request(transportType: RouteTransportTypes.cycling)?.places == [Stops.home, Stops.bakery, Stops.office],
            "A complete draft requests its stops in order")
        let loop = MultiStopRouteDraft(places: [Stops.home, Stops.bakery, Stops.home])
        check(loop.issue == nil, "A loop may return to its start")

        draft.moveStop(id: stopID, by: -1)
        check(draft.stops.compactMap(\.place?.label) == ["Bakery", "Home", "Office"], "Move earlier swaps with the previous stop")
        draft.moveStop(id: stopID, by: -1)
        check(draft.stops[0].id == stopID, "A stop cannot move before the start")
        draft.reverse()
        check(draft.stops.compactMap(\.place?.label) == ["Office", "Home", "Bakery"], "Reverse flips the visiting order")
        draft.moveStops(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        check(draft.stops.compactMap(\.place?.label) == ["Home", "Bakery", "Office"],
            "List moves use offsets in the unmodified order")

        while draft.addStop() != nil {}
        check(draft.stops.count == MultiStopRouteDraft.maximumStops && !draft.canAddStop && draft.addStop() == nil,
            "Stops are capped at the route limit")
        check(draft.role(at: 1) == .stop(1) && draft.role(at: 8) == .stop(8) && draft.role(at: 9) == .destination,
            "Intermediate stops are numbered by position")
        draft.removeStops(atOffsets: IndexSet(0..<9))
        check(draft.stops.count == MultiStopRouteDraft.maximumStops, "Removal can never leave fewer than two stops")
        draft.removeStops(atOffsets: IndexSet(2..<9))
        check(draft.stops.count == 3 && draft.canRemoveStop, "Empty stops can be removed together")
        draft.removeStop(id: draft.stops[1].id)
        check(draft.stops.compactMap(\.place?.label) == ["Home", "Office"] && !draft.canRemoveStop,
            "Removing the last intermediate stop keeps start and destination")
        draft.removeStop(id: draft.stops[0].id)
        check(draft.stops.count == 2, "A start or destination cannot be removed from a two-stop route")
    }

    static func multiStopReorderingReusesLegs() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let planner = f.makePlanner()
        var draft = MultiStopRouteDraft(places: [Stops.home, Stops.bakery, Stops.office])
        planner.plan(draft.request(transportType: RouteTransportTypes.cycling))
        f.factory.tasks[0].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[1].succeed(with: [Stops.bakeryToOffice])
        guard let original = planner.readyPlan else { preconditionFailure("Expected a ready plan") }

        draft.moveStops(fromOffsets: IndexSet(integer: 2), toOffset: 1)
        planner.plan(draft.request(transportType: RouteTransportTypes.cycling))
        check(f.factory.tasks.count == 3 &&
            Stops.endpoints(f.factory.tasks[2]) == [Stops.home.mapCoordinate, Stops.office.mapCoordinate],
            "Reordering requests the changed first leg")
        f.factory.tasks[2].succeed(with: [Stops.homeToOffice])
        check(f.factory.tasks.count == 4 &&
            Stops.endpoints(f.factory.tasks[3]) == [Stops.office.mapCoordinate, Stops.bakery.mapCoordinate],
            "Reordering requests the changed second leg")
        f.factory.tasks[3].succeed(with: [Stops.officeToBakery])
        guard let reordered = planner.readyPlan else { preconditionFailure("Expected a reordered plan") }
        let reorderedEnd = try MapKitRouteAdapter.route(from: Stops.officeToBakery).points.last
        check(reordered.route.steps.map(\.instruction).contains("Arrive at Office") &&
            !reordered.route.steps.map(\.instruction).contains("Arrive at Bakery") &&
            reordered.route.destination.label == "Bakery" &&
            reordered.route.points.last == reorderedEnd,
            "The stitched route follows the new stop order")

        draft.moveStops(fromOffsets: IndexSet(integer: 1), toOffset: 3)
        check(draft.stops.compactMap(\.place?.label) == ["Home", "Bakery", "Office"], "The original order is restored")
        planner.plan(draft.request(transportType: RouteTransportTypes.cycling))
        check(f.factory.tasks.count == 4 && planner.readyPlan?.route.points == original.route.points &&
            planner.readyPlan?.route.steps == original.route.steps,
            "Restoring the order reuses both cached legs without another request")

        planner.plan(MultiStopRouteRequest(
            places: [Stops.home, Stops.bakery, Stops.office],
            transportType: .walking
        ))
        check(f.factory.tasks.count == 5 && f.factory.tasks[4].request.transportType == .walking,
            "Cached legs are never reused for another travel mode")
    }

    static func multiStopStaleResultsAndCancellation() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let planner = f.makePlanner()
        let threeStops = Stops.request([Stops.home, Stops.bakery, Stops.office])
        planner.plan(threeStops)
        let superseded = f.factory.tasks[0]
        planner.plan(threeStops)
        check(f.factory.tasks.count == 1 && !superseded.isCancelled,
            "Repeating the current request keeps its in-flight leg")
        let twoStops = Stops.request([Stops.home, Stops.office])
        planner.plan(twoStops)
        check(superseded.isCancelled && f.factory.tasks.count == 2,
            "Editing the stops cancels the superseded leg request")
        superseded.succeed(with: [Stops.homeToBakery])
        check(f.factory.tasks.count == 2 && planner.readyPlan == nil && Stops.progress(planner) == [0, 1],
            "A late response for superseded stops is discarded")
        f.factory.tasks[1].succeed(with: [Stops.homeToOffice])
        check(planner.readyPlan?.request == twoStops && planner.readyPlan?.legs.count == 1,
            "Only the current stops produce a preview")

        planner.plan(threeStops)
        check(f.factory.tasks.count == 3 &&
            Stops.endpoints(f.factory.tasks[2]) == [Stops.home.mapCoordinate, Stops.bakery.mapCoordinate],
            "A discarded response was never cached")
        planner.cancel()
        check(f.factory.tasks[2].isCancelled && planner.request == nil && Stops.isIdle(planner),
            "Cancel stops the in-flight leg and clears the plan")
        f.factory.tasks[2].succeed(with: [Stops.homeToBakery])
        check(f.factory.tasks.count == 3 && Stops.isIdle(planner) && planner.readyPlan == nil,
            "A response after cancellation has no effect")
        planner.plan(nil)
        check(Stops.isIdle(planner) && f.factory.tasks.count == 3, "An incomplete draft requests nothing")
    }

    static func multiStopLegFailuresAndRetry() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let planner = f.makePlanner()
        let request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        planner.plan(request)
        f.factory.tasks[0].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[1].fail(with: MKError(.directionsNotFound))
        check(planner.failure == .leg(index: 1, message: "No route was found from Bakery to Office.") &&
            planner.readyPlan == nil,
            "A failed leg names its stops and offers nothing to save")
        planner.plan(request)
        check(f.factory.tasks.count == 2, "A failed request is not repeated automatically")
        planner.retry()
        check(f.factory.tasks.count == 3 &&
            Stops.endpoints(f.factory.tasks[2]) == [Stops.bakery.mapCoordinate, Stops.office.mapCoordinate],
            "Retry requests only the failed leg")
        f.factory.tasks[2].fail(with: MKError(.loadingThrottled))
        check(planner.failure?.legIndex == 1 && planner.failure?.message.contains("busy") == true,
            "Throttling is reported as temporary")
        planner.retry()
        f.factory.tasks[3].fail(with: URLError(.notConnectedToInternet))
        check(planner.failure?.message.contains("connection") == true, "Offline failures ask for a connection")
        planner.retry()
        f.factory.tasks[4].succeed(with: [])
        check(planner.failure == .leg(index: 1, message: "No route was found from Bakery to Office."),
            "An empty response is a leg failure")
        planner.retry()
        // One segment beyond the device's 16-bit route-window delta range.
        f.factory.tasks[5].succeed(with: [TestRoute(instructions: "Continue", coordinates: [
            Stops.bakeryPoint, CLLocationCoordinate2D(latitude: 51.6, longitude: -0.098)
        ])])
        check(planner.failure?.legIndex == 1, "A response that cannot be normalized safely is rejected")
        planner.retry()
        f.factory.tasks[6].succeed(with: [Stops.bakeryToOffice])
        check(planner.readyPlan?.legs.count == 2 && f.factory.tasks.count == 7,
            "The route completes once the failed leg succeeds")
    }

    /// Where Apple Maps has no cycling coverage, each cycling leg falls back
    /// to car directions. A leg prefers a car route without highways or tolls,
    /// is timed at a cycling pace, and the plan says which legs are car
    /// directions; failures say what actually went wrong.
    static func multiStopCarFallbackWhereCyclingIsUnavailable() throws {
        func directionsError(_ code: Int) -> NSError {
            NSError(domain: MKErrorDomain, code: Int(MKError.Code.serverFailure.rawValue),
                    userInfo: [CyclingDirectionsFallback.directionsErrorCodeKey: code])
        }
        let outOfCoverage = directionsError(8)
        func isCarAvoidingHighwaysAndTolls(_ task: TestNavigationDirectionsTask) -> Bool {
            task.request.transportType == .automobile &&
                task.request.highwayPreference == .avoid &&
                task.request.tollPreference == .avoid &&
                task.request.requestsAlternateRoutes
        }
        // MapKit's faster car alternative on a motorway, straight to the bakery.
        func motorwayToBakery() -> TestRoute {
            let route = TestRoute(instructions: "Join the motorway",
                                  coordinates: [Stops.homePoint, Stops.bakeryPoint],
                                  expectedTravelTime: 30)
            route.simulatedHighways = true
            return route
        }

        let f = MultiStopFixture(); defer { f.cleanup() }
        let planner = f.makePlanner()
        let request = Stops.request([Stops.home, Stops.bakery, Stops.office])
        planner.plan(request)
        f.factory.tasks[0].fail(with: outOfCoverage)
        check(f.factory.tasks.count == 2 && isCarAvoidingHighwaysAndTolls(f.factory.tasks[1]) &&
              Stops.endpoints(f.factory.tasks[1]) == [Stops.home.mapCoordinate, Stops.bakery.mapCoordinate],
              "A leg without cycling coverage asks for car directions between the same stops")
        let clearLeg = Stops.homeToBakery
        f.factory.tasks[1].succeed(with: [motorwayToBakery(), clearLeg])
        check(f.factory.tasks.count == 3 && f.factory.tasks[2].request.transportType == RouteTransportTypes.cycling,
              "The next leg still asks for cycling directions first")
        f.factory.tasks[2].succeed(with: [Stops.bakeryToOffice])
        guard let plan = planner.readyPlan else {
            check(false, "The plan completes")
            return
        }
        check(plan.carDirectionLegs == [0] && plan.carDirectionLegsWithHighwaysOrTolls.isEmpty,
              "Only the car leg is marked, and it is the one without highways")
        check(plan.legs[0].steps.map(\.instruction).contains("Turn right onto Canal Street"),
              "The leg follows the local road, not the faster motorway")
        let cyclingTime = clearLeg.distance / CyclingDirectionsFallback.cyclingSpeedMetersPerSecond
        check(abs((plan.legs[0].expectedTravelTimeSeconds ?? 0) - cyclingTime) < 0.001,
              "The car leg is timed at a cycling pace")
        check(plan.carDirectionsNotice ==
                "No cycling directions for 1 of 2 legs: car directions without highways or tolls",
              "The summary counts the car legs")

        // Reusing cached legs keeps the marks without asking again.
        planner.plan(Stops.request([Stops.home, Stops.bakery]))
        check(f.factory.tasks.count == 3 && planner.readyPlan?.carDirectionLegs == [0] &&
              planner.readyPlan?.carDirectionsNotice ==
                "No cycling directions here: car directions without highways or tolls",
              "A cached car leg is reused and still marked")

        // A car leg that can only use a motorway is offered with a warning.
        let motorwayOnly = f.makePlanner()
        motorwayOnly.plan(Stops.request([Stops.home, Stops.bakery]))
        f.factory.tasks[3].fail(with: outOfCoverage)
        f.factory.tasks[4].succeed(with: [motorwayToBakery()])
        check(motorwayOnly.readyPlan?.carDirectionLegsWithHighwaysOrTolls == [0] &&
              motorwayOnly.readyPlan?.carDirectionsNotice ==
                "No cycling directions here: car directions; 1 car leg uses highways or toll roads, check they suit a bike",
              "A motorway car leg is named in the summary")

        // Failures name their real cause.
        let failing = f.makePlanner()
        failing.plan(request)
        f.factory.tasks[5].fail(with: outOfCoverage)
        f.factory.tasks[6].fail(with: directionsError(16))
        check(failing.failure == .leg(index: 0, message:
                "Apple Maps has no cycling directions here and found no car route from Home to Bakery."),
              "A car request without a route says cycling is unavailable and no car route was found")
        failing.retry()
        f.factory.tasks[7].fail(with: outOfCoverage)
        f.factory.tasks[8].fail(with: URLError(.notConnectedToInternet))
        check(failing.failure?.message.contains("connection") == true,
              "A car request that lost the connection asks for one")
        failing.retry()
        f.factory.tasks[9].fail(with: directionsError(16))
        check(f.factory.tasks.count == 10 &&
              failing.failure == .leg(index: 0, message: "No route was found from Home to Bakery."),
              "Not reachable is reported as no route, without a car request")

        // A chosen travel mode is never replaced.
        let driving = f.makePlanner()
        driving.plan(MultiStopRouteRequest(places: [Stops.home, Stops.office], transportType: .automobile))
        f.factory.tasks[10].fail(with: outOfCoverage)
        check(f.factory.tasks.count == 11 &&
              driving.failure == .leg(index: 0, message:
                "Apple Maps has no directions for this travel mode from Home to Office."),
              "A chosen car route is not retried and says why it failed")
    }

    static func multiStopJoinsAndRouteLimits() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let request = Stops.request([Stops.home, Stops.bakery, Stops.office])

        // MapKit snaps the end of one leg and the start of the next separately.
        let snapped = CLLocationCoordinate2D(latitude: 51.5024, longitude: -0.0980)
        let joining = f.makePlanner()
        joining.plan(request)
        f.factory.tasks[0].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[1].succeed(with: [Stops.leg(snapped, via: Stops.stationPoint, to: Stops.officePoint,
            turn: "Turn left onto Station Road", travelTime: 150)])
        guard let joined = joining.readyPlan else { preconditionFailure("Expected a joined plan") }
        let firstEnd = joined.legs[0].points.last!
        let secondStart = joined.legs[1].points[0]
        let gap = NavigationGeometryV1.distance(from: firstEnd, to: secondStart)
        check(gap > 40 && gap < 50 && joined.route.points.contains(secondStart) &&
            joined.route.steps.map { [$0.geometryStartIndex, $0.geometryEndIndex] } ==
                [[0, 0], [0, 1], [1, 3], [3, 3], [3, 4], [4, 5]],
            "A short join is absorbed by the stop's arrival step")
        check(joined.route.steps[2].distanceMeters == joined.legs[0].steps[2].distanceMeters + gap &&
            abs(joined.route.distanceMeters - (joined.legs[0].distanceMeters + gap + joined.legs[1].distanceMeters)) < 1e-9,
            "The join's length is counted once in step and route distance")
        try joined.route.validate()

        let far = CLLocationCoordinate2D(latitude: 51.5080, longitude: -0.0980)
        let disconnected = f.makePlanner()
        disconnected.plan(request)
        f.factory.tasks[2].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[3].succeed(with: [Stops.leg(far, via: Stops.stationPoint, to: Stops.officePoint,
            turn: "Turn left onto Station Road", travelTime: 150)])
        check(disconnected.failure == .route(message: MultiStopRouteStitchError.disconnected(stopLabel: "Bakery")
            .localizedDescription) && disconnected.readyPlan == nil,
            "A join wider than the snapping tolerance is never bridged off-road")

        let points = f.makePlanner(limits: NavigationRouteLimitsV1(
            maximumPoints: 4, maximumSteps: 2_000, maximumEncodedBytes: 4 * 1_024 * 1_024))
        points.plan(request)
        f.factory.tasks[4].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[5].succeed(with: [Stops.bakeryToOffice])
        check(points.failure == .route(message: MultiStopRouteStitchError.tooLong.localizedDescription),
            "Combined geometry over the route limit is rejected before saving")

        let bytes = f.makePlanner(limits: NavigationRouteLimitsV1(
            maximumPoints: 50_000, maximumSteps: 2_000, maximumEncodedBytes: 512))
        bytes.plan(request)
        f.factory.tasks[6].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[7].succeed(with: [Stops.bakeryToOffice])
        check(bytes.failure == .route(message: MultiStopRouteStitchError.tooLong.localizedDescription),
            "A plan the archive store could not hold never offers Save")

        let crowded = f.makePlanner()
        crowded.plan(Stops.request((0...MultiStopRouteDraft.maximumStops).map {
            Stops.place("Stop \($0)", CLLocationCoordinate2D(latitude: 51.5 + Double($0) * 0.001, longitude: -0.1))
        }))
        check(crowded.failure != nil && f.factory.tasks.count == 8, "Too many stops request nothing")

        let leg = try MapKitRouteAdapter.route(from: Stops.homeToBakery)
        for (legs, labels) in [
            ([changedProvider(leg, RouteProviderPolicyV1.importedGPX)], ["Home", "Bakery"]),
            ([leg], ["Home"]),
            ([leg], ["Home", " "]),
            ([], ["Home"])
        ] {
            do {
                _ = try MultiStopRouteStitcher.stitch(legs: legs, stopLabels: labels)
                preconditionFailure("Expected invalid legs to be rejected")
            } catch {
                check(error as? MultiStopRouteStitchError == .invalidLegs,
                    "Only same-provider MapKit legs with one label per stop are stitched")
            }
        }
    }

    static func multiStopSaveReloadAndOfflineNavigation() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let planner = f.makePlanner()
        planner.plan(Stops.request([Stops.home, Stops.bakery, Stops.office]))
        f.factory.tasks[0].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[1].succeed(with: [Stops.bakeryToOffice])
        guard let plan = planner.readyPlan else { preconditionFailure("Expected a ready plan") }

        var interaction = OfflineRouteSaveInteraction()
        interaction.select(plan.draft)
        check(interaction.proposedName == "Home → Office via Bakery", "The save sheet proposes the stop list as a name")
        interaction.save(now: f.now) { try f.library.saveOffline($0, name: $1) }
        guard let saved = interaction.result else { preconditionFailure("Expected a saved route") }
        check(!saved.alreadySaved && saved.summary.name == "Home → Office via Bakery" &&
            saved.summary.providerID == RouteProviderPolicyV1.mapKit.providerID,
            "The multi-stop route is saved as one Apple Maps route")

        let restarted = f.makeLibrary()
        check(restarted.routes == [saved.summary], "The saved route survives a library restart")
        let archive = try restarted.offlineArchive(for: saved.summary)
        check(archive.route.points == plan.route.points && archive.route.steps == plan.route.steps,
            "Reloaded geometry and every leg's instructions match the preview")
        check(archive.route.distanceMeters == plan.route.distanceMeters &&
            archive.route.expectedTravelTimeSeconds == 270 &&
            archive.route.source.label == "Home" && archive.route.destination.label == "Office" &&
            archive.route.provider == RouteProviderPolicyV1.mapKitSavedOnPhone,
            "Reloaded distances, endpoints and phone-only provenance are preserved")
        check(!restarted.canSendToWatch(saved.summary), "Apple Maps provider policy keeps the route off Apple Watch")
        failure { _ = try archive.encoded(purpose: .watchTransfer, now: f.now) }
        let preview = try restarted.mapSelection(for: saved.summary)
        check(preview.route.points == plan.route.points, "The saved-route map preview shows the whole route")
        let repeated = try restarted.saveOffline(plan.draft, name: "Again")
        check(repeated.alreadySaved && repeated.summary == saved.summary, "Saving the same plan again keeps one route")

        let directions = TestNavigationDirectionsFactory()
        let coordinator = BikeComputerCoordinator(destinationStore: SavedDestinationStore(defaults: f.defaults),
            directionsFactory: directions.makeTask, startServices: false, now: { f.now })
        try coordinator.startOfflineNavigation(archive)
        check(coordinator.isNavigating && coordinator.offlineRouteSummary == saved.summary &&
            coordinator.offlineRoutePolyline?.pointCount == archive.route.points.count && directions.tasks.isEmpty,
            "Offline navigation shows the full stitched route without directions requests")
        coordinator.stopNavigation()

        // The iPhone engine drives both the iPhone banner and the Bicino device.
        let engine = NavigationEngine(now: { f.now })
        defer { engine.stopNavigation() }
        let points = archive.route.points
        try engine.startOfflineNavigation(archive: archive, initialLocation: Stops.fix(points[0], at: f.now))
        func ride(_ point: RouteCoordinateV1) {
            f.now.addTimeInterval(5)
            _ = engine.processExternalLocation(Stops.fix(point, at: f.now))
        }
        ride(points[0])
        ride(points[1])
        check(engine.offlineSnapshotForTesting?.instruction == "Arrive at Bakery" &&
            engine.offlineSnapshotForTesting?.maneuver == .straight &&
            engine.currentInstruction == "Arrive at Bakery",
            "Approaching a stop announces it by name")
        check(engine.offlineSnapshotForTesting?.routeWindow.isEmpty == false,
            "The runtime still produces the device route window at the stop")
        ride(points[2])
        ride(points[2])
        ride(points[3])
        check(engine.isNavigating &&
            engine.offlineSnapshotForTesting?.instruction == "Your destination is on the left",
            "Reaching a stop continues with the next leg")
        ride(points[4])
        check(!engine.isNavigating, "Passing a stop never ends navigation; the final destination does")
    }

    /// Round trips pass the same place more than once: a loop starts and ends
    /// at home, and an out-and-back returns along the street it came out on.
    static func multiStopRoundTripNavigation() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let planner = f.makePlanner()
        func savedArchive(_ places: [MultiStopRoutePlace], legs: [TestRoute]) throws -> NavigationRouteArchiveV1 {
            let taskCount = f.factory.tasks.count
            planner.plan(Stops.request(places))
            for (offset, leg) in legs.enumerated() {
                f.factory.tasks[taskCount + offset].succeed(with: [leg])
            }
            guard let plan = planner.readyPlan else { preconditionFailure("Expected a round-trip plan") }
            let saved = try f.library.saveOffline(plan.draft, name: plan.route.name ?? "Round trip")
            return try f.library.offlineArchive(for: saved.summary)
        }
        func ride(_ engine: NavigationEngine, _ point: RouteCoordinateV1) {
            f.now.addTimeInterval(5)
            _ = engine.processExternalLocation(Stops.fix(point, at: f.now))
        }

        let lookout = CLLocationCoordinate2D(latitude: 51.5020, longitude: -0.1000)
        let outAndBack = try savedArchive([Stops.home, Stops.place("Lookout", lookout), Stops.home], legs: [
            Stops.leg(Stops.homePoint, via: Stops.canalPoint, to: lookout,
                turn: "Head north on High Street", travelTime: 100),
            Stops.leg(lookout, via: Stops.canalPoint, to: Stops.homePoint,
                turn: "Head south on High Street", travelTime: 100)
        ])
        let returnTrip = NavigationEngine(now: { f.now })
        defer { returnTrip.stopNavigation() }
        let path = outAndBack.route.points
        check(path.count == 5 && path[1] == path[3] && path[0] == path[4],
            "The out-and-back retraces the same street")
        try returnTrip.startOfflineNavigation(archive: outAndBack, initialLocation: Stops.fix(path[0], at: f.now))
        // The rider turns back 15 m before the lookout, inside its arrival band.
        let turnaround = RouteCoordinateV1(latitude: path[2].latitude - 15 / 111_320, longitude: path[2].longitude)
        for point in [path[0], path[1], turnaround, turnaround] { ride(returnTrip, point) }
        let atTurnaround = returnTrip.offlineSnapshotForTesting?.routeRemainingDistanceMeters ?? 0
        ride(returnTrip, path[3])
        check(returnTrip.isNavigating &&
            (returnTrip.offlineSnapshotForTesting?.routeRemainingDistanceMeters ?? .infinity) < atTurnaround - 50 &&
            returnTrip.offlineSnapshotForTesting?.instruction == "Arrive at the destination",
            "Guidance keeps progressing on the way back along the same street")
        ride(returnTrip, path[4])
        check(!returnTrip.isNavigating, "An out-and-back finishes when the rider is home again")

        let millLane = CLLocationCoordinate2D(latitude: 51.5000, longitude: -0.0980)
        let loop = try savedArchive([Stops.home, Stops.bakery, Stops.home], legs: [
            Stops.homeToBakery,
            Stops.leg(Stops.bakeryPoint, via: millLane, to: Stops.homePoint,
                turn: "Turn right onto Mill Lane", travelTime: 120)
        ])
        let loopRide = NavigationEngine(now: { f.now })
        defer { loopRide.stopNavigation() }
        // Slightly nearer the closing street than the first one, at home.
        let nearHome = RouteCoordinateV1(latitude: 51.500009, longitude: -0.099957)
        try loopRide.startOfflineNavigation(archive: loop, initialLocation: Stops.fix(nearHome, at: f.now))
        check(loopRide.isNavigating &&
            loopRide.offlineSnapshotForTesting?.instruction == "Turn right onto Canal Street" &&
            (loopRide.offlineSnapshotForTesting?.routeRemainingDistanceMeters ?? 0) > loop.route.distanceMeters - 20,
            "Starting a loop at home begins the loop instead of finishing it")
        let ring = loop.route.points
        for point in [ring[0], ring[1], ring[2], ring[2], ring[3]] { ride(loopRide, point) }
        check(loopRide.isNavigating, "The loop is still navigating on its last street")
        ride(loopRide, ring[4])
        check(!loopRide.isNavigating, "The loop finishes back at home")
    }

    static func multiStopPlaceResolution() throws {
        final class PendingSearches {
            var continuations: [CheckedContinuation<[MKMapItem], Error>] = []
        }
        func pump(timeout: TimeInterval = 2, until condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return condition()
        }
        func item(_ coordinate: CLLocationCoordinate2D) -> MKMapItem {
            if #available(iOS 26.0, macOS 26.0, *) {
                return MKMapItem(
                    location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude),
                    address: nil
                )
            }
            return MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        }
        let pending = PendingSearches()
        let resolver = RouteStopPlaceResolver { _ in
            try await withCheckedThrowingContinuation { pending.continuations.append($0) }
        }
        var resolved: [MultiStopRoutePlace] = []
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = "Bakery"

        resolver.resolve(request, id: "first", label: "Old pick", origin: .search) { resolved.append($0) }
        check(pump { pending.continuations.count == 1 } && resolver.pendingID == "first",
            "A picked completion is resolved before it becomes a stop")
        resolver.resolve(request, id: "second", label: "Bakery", subtitle: "High Street", origin: .search) {
            resolved.append($0)
        }
        check(pump { pending.continuations.count == 2 } && resolver.pendingID == "second",
            "A newer pick replaces the pending one")
        pending.continuations[0].resume(returning: [item(Stops.officePoint)])
        _ = pump(timeout: 0.2) { false }
        check(resolved.isEmpty && resolver.pendingID == "second", "A superseded search response never becomes a stop")
        pending.continuations[1].resume(returning: [item(Stops.bakeryPoint)])
        check(pump { resolved.count == 1 } &&
            resolved[0] == MultiStopRoutePlace(label: "Bakery", subtitle: "High Street",
                mapCoordinate: Stops.bakeryPoint, origin: .search) &&
            resolver.pendingID == nil && resolver.errorMessage == nil,
            "The newest pick resolves to its MapKit coordinate")

        resolver.resolve(request, id: "third", label: "Nowhere", origin: .search) { resolved.append($0) }
        check(pump { pending.continuations.count == 3 }, "A failing pick is pending")
        pending.continuations[2].resume(throwing: MKError(.placemarkNotFound))
        check(pump { resolver.errorMessage != nil } && resolved.count == 1 && resolver.pendingID == nil,
            "A failed search shows an error and adds no stop")

        resolver.resolve(request, id: "fourth", label: "Closed", origin: .search) { resolved.append($0) }
        check(pump { pending.continuations.count == 4 } && resolver.errorMessage == nil,
            "A new pick clears the previous error")
        resolver.cancel()
        pending.continuations[3].resume(returning: [item(Stops.homePoint)])
        _ = pump(timeout: 0.2) { false }
        check(resolved.count == 1 && resolver.pendingID == nil, "Leaving the search screen discards its pending pick")
    }

    static func multiStopDirectNavigationIsolation() throws {
        let f = MultiStopFixture(); defer { f.cleanup() }
        let directions = TestNavigationDirectionsFactory()
        let coordinator = BikeComputerCoordinator(destinationStore: SavedDestinationStore(defaults: f.defaults),
            directionsFactory: directions.makeTask, startServices: false, now: { f.now })
        defer { coordinator.stopNavigation() }
        let planner = f.makePlanner()
        let start = MKMapItem(placemark: MKPlacemark(coordinate: Stops.homePoint))
        let finish = MKMapItem(placemark: MKPlacemark(coordinate: Stops.officePoint))
        coordinator.planNavigation(from: .mapItem(start), to: .mapItem(finish),
            transportType: RouteTransportTypes.cycling, isTestMode: true)
        planner.plan(Stops.request([Stops.home, Stops.bakery, Stops.office]))
        f.factory.tasks[0].succeed(with: [Stops.homeToBakery])
        f.factory.tasks[1].succeed(with: [Stops.bakeryToOffice])
        check(directions.tasks.count == 1 && !directions.tasks[0].isCancelled &&
            coordinator.routeCalculation.isCalculating && planner.readyPlan != nil,
            "Creating a multi-stop route never cancels or replaces direct planning")
        directions.tasks[0].succeed(with: [TestRoute(instructions: "Continue",
            coordinates: [Stops.homePoint, Stops.officePoint], expectedTravelTime: 300)])
        check(coordinator.routeAlternatives.count == 1 &&
            coordinator.routeAlternatives[0].canonicalRoute.points.count == 2 &&
            directions.tasks[0].request.requestsAlternateRoutes,
            "Direct planning stays one request to one destination with alternatives")
        planner.cancel()
        check(coordinator.routeAlternatives.count == 1, "Closing the creator leaves direct planning alone")
        coordinator.selectRouteAlternative(coordinator.routeAlternatives[0].id)
        coordinator.startSelectedRoute()
        check(coordinator.isNavigating && coordinator.currentRoute != nil && f.factory.tasks.count == 2,
            "Direct navigation starts without the route creator")

        let content = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/ContentView.swift", encoding: .utf8)
        let search = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/RouteInputView.swift", encoding: .utf8)
        let section = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/PlannedRoutesView.swift", encoding: .utf8)
        let settings = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift", encoding: .utf8)
        let panel = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/SavedRoutesLibraryView.swift", encoding: .utf8)
        let creator = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Views/RouteCreatorPanel.swift", encoding: .utf8)
        let creation = try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/Managers/RouteCreationSession.swift", encoding: .utf8)
        check(!search.contains("MultiStop") && !search.contains("RouteCreat"),
            "Direct destination search has no waypoint UI")
        check(section.contains("onCreateRoute()") && !section.contains("onSaveOnlineRoute(nil)") &&
            section.contains("onSaveOnlineRoute(favorite)") &&
            section.contains(".disabled(mapAction?.isNavigationActive == true)"),
            "Only Create a Route opens the creator, never during navigation; a favorite keeps single-destination planning")
        check(content.contains("onSaveOnlineRoute: openOfflineRouteSearch") &&
            content.contains("beginOfflineRouteSearch(destination: destination)"),
            "Favorite route planning keeps its main-map flow")
        check(settings.contains("onCreateRoute: onCreateRoute") && panel.contains("onCreateRoute: onCreateRoute") &&
            !settings.contains("RouteCreatorView(") && !panel.contains("RouteCreatorView(") &&
            content.contains("onCreateRoute: openRouteCreator") &&
            !FileManager.default.fileExists(atPath: "ios-app/BikeComputer/BikeComputer/Views/RouteCreatorView.swift"),
            "Settings and the Saved Routes shortcut both hand Create a Route to the main map")
        check(content.contains("RouteCreatorPanel(") && content.contains("case .saveCreatedRoute(let draft):") &&
            content.contains("routeCreation.finishSave(result, destinationStore: coordinator.destinationStore)") &&
            content.contains("onRouteCreationLongPress: isCreatingRoute") &&
            content.contains("&& !onlinePlaces.isActive && !routeCreation.isActive"),
            "The main map's panel saves through the shared sheet and touch and hold adds stops instead of a pin")
        check(content.contains("bicycleRoutes: BicinoBicycleRouteService(") &&
            content.contains("transport: BicycleRouteClient(serviceSession: bicinoServiceSession)") &&
            creation.contains("bicycleProfile: travelMode.bicycleProfile"),
            "The main map's creator asks Bicino's bicycle route service for its bike modes")
        check(creation.contains("guard let plan = planner.readyPlan, plan.request == request") &&
            creator.contains(".disabled(session.currentPlan == nil)"),
            "Save is offered only for the plan of the stops shown")
        check(creator.contains("if session.hasPickedPlace {") &&
            creator.contains("isConfirmingDiscard = true") &&
            creator.contains("Button(\"Discard Route\", role: .destructive, action: onCancel)") &&
            creator.contains("Button(\"Keep Editing\", role: .cancel) {}") &&
            creator.contains("cancelButton\n                Spacer()\n                saveButton"),
            "Cancel asks before it discards a route with a picked place")
        let deleteCalls = section.components(separatedBy: "try routeLibrary.delete(route)").count - 1
        check(section.contains("routePendingDeletion = route.id") && deleteCalls == 1 &&
            section.contains("Button(\"Delete Route\", role: .destructive) { delete(route) }") &&
            section.contains("get: { routePendingDeletion == route.id }") &&
            section.contains("guard !isBusy(routeLibrary.watchSyncState[identity] ?? .localOnly) else { return }") &&
            section.contains("if isBusy(status), routePendingDeletion == route.id {") &&
            section.contains("\"Delete “\\(displayName)”?\"") &&
            section.contains("Text(\"This can’t be undone.\")"),
            "The trash button asks before a saved route is deleted")
        check(!creator.contains("EditButton") && !creator.contains("Button(editMode") &&
            !creator.contains("Stops are visited in order") &&
            creator.contains(".environment(\\.editMode, .constant(.active))") &&
            creator.contains(".onMove { session.moveStops(fromOffsets: $0, toOffset: $1) }"),
            "Stops reorder by their drag handles without an Edit button or ordering footer")
    }
}
