import Combine
import CoreLocation
import Foundation
import MapKit

@main
@MainActor
enum WatchOnlineNavigationTests {
    static func main() async throws {
        try testWatchLocalPolicyAuthority()
        try testFavoriteRevisionReconciliation()
        try await testOfflinePolicyMakesNoRequest()
        try await testExplicitOfflineIntentSurvivesPolicyAndNetworkChanges()
        try await testStaleStartAnywayRequestsFreshFixAndWaits()
        try await testAdvisoryNetworkAndPolicyGeneration()
        try await testSavedRouteDetourStopsWhenOnlineRoutingTurnsOff()
        try await testRerouteFailurePreservesLoadedRoute()
        try await testNavigationPresentationAndIndependentRecovery()
        try await testProviderFallsBackToCarWhereCyclingIsUnavailable()
        try await testProviderPrefersCarRoutesWithoutHighwaysOrTolls()
        try await testProviderReportsOtherFailuresUnchanged()
        try await testProviderStartsNoCarRequestAfterCancellation()
        try await testCarDirectionsNoticeFollowsTheActiveRoute()
        try await testCyclingRerouteCanFallBackToCar()
        print("WatchOnlineNavigationTests passed")
    }

    private static let clearCarNotice =
        "No cycling directions here: car route without highways or tolls"

    /// Where Apple Maps has no cycling coverage (the UAE, for example), a
    /// cycling request fails with the server-failure code and directions
    /// error 8. The provider then asks for car directions that avoid highways
    /// and tolls for the same endpoints, as iPhone does.
    private static func testProviderFallsBackToCarWhereCyclingIsUnavailable()
        async throws {
        let directions = TestDirectionsFactory()
        let provider = WatchOnlineRouteProvider(
            directionsFactory: { directions.make($0) }
        )
        directions.outcomes = [
            .failure(directionsError(8)),
            .routes([TestMapKitRoute(distance: 380)]),
        ]
        let options = try await provider.routes(for: providerRequest())
        let cycling = directions.requests.first
        let car = directions.requests.last
        expect(
            directions.requests.count == 2 &&
                cycling?.transportType == .cycling &&
                cycling?.highwayPreference == .any &&
                cycling?.tollPreference == .any &&
                cycling?.requestsAlternateRoutes == false,
            "the first request asks for plain cycling directions"
        )
        expect(
            car?.transportType == .automobile &&
                car?.highwayPreference == .avoid &&
                car?.tollPreference == .avoid,
            "out of cycling coverage the request is repeated as car " +
                "directions that avoid highways and tolls"
        )
        expect(
            car?.source != nil && car?.source === cycling?.source &&
                car?.destination != nil &&
                car?.destination === cycling?.destination &&
                car?.requestsAlternateRoutes == true,
            "the car request keeps the endpoints and asks for alternatives, " +
                "to find a route without highways or tolls"
        )
        let option = options.first
        expect(
            options.count == 1 &&
                option?.notice == clearCarNotice &&
                option?.route.transportType == .cycling &&
                option?.route.provider == RouteProviderPolicyV1.mapKit,
            "the car route says it has no highways or tolls; the ride stays cycling"
        )
        expect(
            option?.route.expectedTravelTimeSeconds.map {
                abs($0 - 380 / (15_000.0 / 3_600)) < 0.001
            } == true,
            "the car route is timed at a cycling pace, not a car's"
        )

        let cyclingDirections = TestDirectionsFactory()
        let cyclingProvider = WatchOnlineRouteProvider(
            directionsFactory: { cyclingDirections.make($0) }
        )
        // MapKit's own advice on a cycling route is not a car notice.
        cyclingDirections.outcomes = [
            .routes([TestMapKitRoute(advisories: ["Steep climb ahead"])]),
        ]
        let cyclingOptions = try await cyclingProvider.routes(
            for: providerRequest()
        )
        expect(
            cyclingDirections.requests.count == 1 &&
                cyclingOptions.count == 1 &&
                cyclingOptions.first?.notice == nil,
            "cycling directions where Apple Maps has them make one request " +
                "and carry no car notice"
        )
    }

    /// Avoiding highways and tolls is only a preference to MapKit, which
    /// still offers routes on them. Routes without them come first, shortest
    /// first; with none, the shortest car route says what it uses.
    private static func testProviderPrefersCarRoutesWithoutHighwaysOrTolls()
        async throws {
        let directions = TestDirectionsFactory()
        let provider = WatchOnlineRouteProvider(
            directionsFactory: { directions.make($0) }
        )
        let mixed: () -> [MKRoute] = {
            [
                TestMapKitRoute(
                    distance: 300,
                    highways: true,
                    tolls: true,
                    name: "Sheikh Zayed Road"
                ),
                TestMapKitRoute(distance: 450, name: "Al Wasl Road"),
                TestMapKitRoute(distance: 400, name: "Jumeira Street"),
            ]
        }
        directions.outcomes = [
            .failure(directionsError(8)),
            .routes(mixed()),
            .failure(directionsError(8)),
            .routes([
                TestMapKitRoute(distance: 300, highways: true),
                TestMapKitRoute(distance: 250, tolls: true),
            ]),
            .failure(directionsError(8)),
            .routes(mixed()),
        ]
        let single = try await provider.routes(for: providerRequest())
        expect(
            single.count == 1 &&
                single.first?.route.name == "Jumeira Street" &&
                single.first?.notice == clearCarNotice,
            "one route: the shortest without highways or tolls"
        )
        let onlyBusyRoads = try await provider.routes(for: providerRequest())
        expect(
            onlyBusyRoads.count == 1 &&
                onlyBusyRoads.first?.route.distanceMeters == 250 &&
                onlyBusyRoads.first?.notice ==
                    "No cycling directions here: car route uses toll " +
                    "roads; check it suits a bike",
            "without such a route, the shortest car route says what it uses"
        )
        let alternatives = try await provider.routes(
            for: providerRequest(alternatives: true)
        )
        expect(
            alternatives.map(\.route.name) ==
                ["Jumeira Street", "Al Wasl Road"] &&
                alternatives.allSatisfy { $0.notice == clearCarNotice },
            "alternatives keep every route without highways or tolls, " +
                "shortest first"
        )
        expect(
            directions.requests.count == 6 &&
                directions.requests.enumerated().allSatisfy {
                    $0.element.transportType ==
                        ($0.offset.isMultiple(of: 2) ? .cycling : .automobile)
                },
            "every call, a reroute too, asks for cycling directions first"
        )
    }

    private static func testProviderReportsOtherFailuresUnchanged()
        async throws {
        let failures: [(String, Error)] = [
            ("not reachable (16)", directionsError(16)),
            ("a plain server failure", MKError(.serverFailure)),
            ("directions not found", MKError(.directionsNotFound)),
            ("throttling", MKError(.loadingThrottled)),
            ("no connection", URLError(.notConnectedToInternet)),
            ("code 8 from another domain", NSError(
                domain: "Other",
                code: Int(MKError.Code.serverFailure.rawValue),
                userInfo: ["MKDirectionsErrorCode": 8]
            )),
        ]
        for (name, failure) in failures {
            let directions = TestDirectionsFactory()
            let provider = WatchOnlineRouteProvider(
                directionsFactory: { directions.make($0) }
            )
            directions.outcomes = [
                .failure(failure),
                .routes([TestMapKitRoute()]),
            ]
            let error = await routeFailure(of: provider, providerRequest())
            expect(
                error.map { sameFailure($0, failure) } == true &&
                    directions.requests.count == 1,
                "\(name) is reported unchanged without a car request"
            )
        }

        let directions = TestDirectionsFactory()
        let provider = WatchOnlineRouteProvider(
            directionsFactory: { directions.make($0) }
        )
        directions.outcomes = [
            .failure(directionsError(8)),
            .failure(MKError(.directionsNotFound)),
            .failure(directionsError(8)),
            .routes([]),
            .failure(directionsError(8)),
            .failure(URLError(.timedOut)),
        ]
        let noCarRoute = await routeFailure(of: provider, providerRequest())
        expect(
            noCarRoute.map { sameFailure($0, directionsError(8)) } == true &&
                directions.requests.count == 2,
            "a car request that finds no route reports why cycling failed"
        )
        let emptyCar = await routeFailure(of: provider, providerRequest())
        expect(
            emptyCar.map { sameFailure($0, directionsError(8)) } == true &&
                directions.requests.count == 4,
            "a car fallback without routes reports why cycling failed"
        )
        let transient = await routeFailure(of: provider, providerRequest())
        expect(
            transient.map { sameFailure($0, URLError(.timedOut)) } == true &&
                directions.requests.count == 6,
            "a car request that fails for a connection reason reports that, " +
                "as iPhone does"
        )
    }

    /// MapKit can still finish a cancelled request with the out-of-coverage
    /// failure (seen on the watchOS 27 simulator), so cancellation must stop
    /// the car request from starting.
    private static func testProviderStartsNoCarRequestAfterCancellation()
        async throws {
        for cancellation in ["provider", "task", "newer request"] {
            let directions = TestDirectionsFactory()
            let provider = WatchOnlineRouteProvider(
                directionsFactory: { directions.make($0) }
            )
            directions.outcomes = [
                .pending,
                .routes([TestMapKitRoute()]),
                .routes([TestMapKitRoute()]),
            ]
            let task = Task { try await provider.routes(for: providerRequest()) }
            await settle()
            switch cancellation {
            case "provider":
                provider.cancel()
            case "task":
                task.cancel()
            default:
                let newer = try await provider.routes(for: providerRequest())
                expect(
                    newer.count == 1 && newer.first?.notice == nil,
                    "the newer request gets its own cycling route"
                )
            }
            directions.tasks.first?.resolve(.failure(directionsError(8)))
            var isCancellation = false
            if case .failure(let error) = await task.result {
                isCancellation = error is CancellationError
            }
            expect(
                isCancellation &&
                    directions.requests.allSatisfy {
                        $0.transportType == .cycling
                    } &&
                    directions.requests.count ==
                        (cancellation == "newer request" ? 2 : 1),
                "cancellation by \(cancellation) starts no car request"
            )
            // The manager cancels the provider with its task; a task
            // cancelled alone leaves the MapKit request running.
            expect(
                cancellation == "task" ||
                    directions.tasks.first?.isCancelled == true,
                "cancellation by \(cancellation) cancels the MapKit request"
            )
        }
    }

    /// The notice belongs to the active route: a car route says what it
    /// uses, its reroute brings its own notice, and stopping clears it.
    private static func testCarDirectionsNoticeFollowsTheActiveRoute()
        async throws {
        let harness = try Harness(network: .available)
        defer { harness.cleanup() }
        harness.settings.setUseWatchCellularConnection(true)
        let highwayNotice =
            "No cycling directions here: car route uses highways; " +
            "check it suits a bike"
        harness.provider.outcomes = [
            .success(route(), notice: clearCarNotice),
            .success(reroutedRoute(), notice: highwayNotice),
        ]
        harness.manager.startOnline(destination: favorite())
        await settle()
        expect(
            harness.manager.snapshot?.routeID == route().id &&
                harness.manager.routeDirectionsNotice == clearCarNotice,
            "a car route starts and says it has no highways or tolls"
        )
        emitOffRoute(harness)
        await settle()
        expect(
            harness.provider.requests.count == 2 &&
                harness.manager.snapshot?.routeID == reroutedRoute().id &&
                harness.manager.onlineStatus == .online &&
                harness.manager.routeDirectionsNotice == highwayNotice,
            "its reroute shows the new route's own notice"
        )
        _ = harness.manager.stopNavigation()
        expect(
            harness.manager.routeDirectionsNotice == nil,
            "stopping navigation clears the notice"
        )
        harness.provider.outcomes = [.success(route())]
        harness.manager.startOnline(destination: favorite())
        await settle()
        expect(
            harness.provider.requests.count == 3 &&
                harness.manager.snapshot?.routeID == route().id &&
                harness.manager.routeDirectionsNotice == nil,
            "a cycling route that follows shows no notice"
        )
    }

    /// A cycling route can lead out of Apple Maps' cycling coverage; its
    /// reroute then comes back as car directions, which the rider is told.
    /// A failed reroute keeps the car route and its notice, and a reroute
    /// that finds cycling directions again clears it.
    private static func testCyclingRerouteCanFallBackToCar() async throws {
        let harness = try Harness(network: .available)
        defer { harness.cleanup() }
        harness.settings.setUseWatchCellularConnection(true)
        let backToCycling = route(
            id: UUID(uuidString: "cccccccc-1111-2222-3333-ffffffffffff")!,
            points: [
                RouteCoordinateV1(latitude: 0.001, longitude: 0.0002),
                RouteCoordinateV1(latitude: 0, longitude: 0.001),
            ],
            distanceMeters: 142
        )
        harness.provider.outcomes = [
            .success(route()),
            .success(reroutedRoute(), notice: clearCarNotice),
            .failure(TestProviderError.unavailable),
            .success(backToCycling),
        ]
        harness.manager.startOnline(destination: favorite())
        await settle()
        expect(
            harness.manager.snapshot?.routeID == route().id &&
                harness.manager.routeDirectionsNotice == nil,
            "a cycling route shows no car notice"
        )
        emitOffRoute(harness)
        await settle()
        expect(
            harness.provider.requests.count == 2 &&
                harness.manager.snapshot?.routeID == reroutedRoute().id &&
                harness.manager.routeDirectionsNotice == clearCarNotice,
            "a cycling reroute that fell back to car directions says so"
        )
        harness.manager.recalculateOnlineRoute()
        await settle()
        expect(
            harness.provider.requests.count == 3 &&
                harness.manager.onlineStatus == .rerouteFailed &&
                harness.manager.snapshot?.routeID == reroutedRoute().id &&
                harness.manager.routeDirectionsNotice == clearCarNotice,
            "a failed reroute keeps the car route and its notice"
        )
        harness.manager.recalculateOnlineRoute()
        await settle()
        expect(
            harness.provider.requests.count == 4 &&
                harness.manager.snapshot?.routeID == backToCycling.id &&
                harness.manager.routeDirectionsNotice == nil,
            "a reroute that finds cycling directions again clears the notice"
        )
    }

    private static func testNavigationPresentationAndIndependentRecovery()
        async throws {
        let harness = try Harness(network: .unavailable)
        defer { harness.cleanup() }
        let savedRoute = route(provider: RouteProviderPolicyV1.importedGPX)
        let archive = try NavigationRouteArchiveV1.create(
            route: savedRoute,
            purpose: .offlineNavigation
        )
        let identity = WatchRouteIdentityV1(archive: archive)
        _ = try harness.library.install(
            try archive.encoded(purpose: .offlineNavigation),
            expectedIdentity: identity
        )
        let sample = NavigationLocationSampleV1(
            coordinate: savedRoute.source.coordinate,
            horizontalAccuracyMeters: 5,
            courseDegrees: 0,
            speedMetersPerSecond: 5,
            altitudeMeters: 0,
            timestamp: Date()
        )
        try harness.journal.save(WatchNavigationJournalV1(
            identity: identity,
            mode: .offline,
            navigationGeneration: 1,
            currentStepIndex: 0,
            lastLocation: WatchNavigationJournalLocationV1(sample),
            startedAt: Date().addingTimeInterval(-30),
            updatedAt: Date()
        ))

        harness.settings.setUseWatchCellularConnection(true)
        harness.network.send(.available)
        harness.manager.recoverIfNeeded()
        await settle()
        harness.provider.outcomes = [.success(reroutedRoute())]
        emitOffRoute(harness)
        harness.manager.recalculateOnlineRoute()
        await settle()
        let recovered = try harness.journal.load(now: Date())
        expect(harness.provider.requests.isEmpty && !harness.manager.canRecalculateOnline &&
               recovered?.identity == identity, "recovery preserves installed identity and forbids replacement")
        expect(
            harness.manager.shouldPresentNavigation &&
                harness.manager.snapshot?.routeID == savedRoute.id &&
                harness.device.demand,
            "navigation recovers and remains present without workout state"
        )
        expect(
            harness.manager.stopNavigation() &&
                !harness.manager.shouldPresentNavigation &&
                !harness.device.demand,
            "stopping navigation independently removes only navigation demand"
        )
    }

    private static func testOfflinePolicyMakesNoRequest() async throws {
        let harness = try Harness(network: .unavailable)
        defer { harness.cleanup() }
        harness.provider.outcomes = [.success(route())]
        harness.manager.startOnline(destination: favorite())
        await settle()
        expect(
            harness.provider.requests.isEmpty &&
                harness.manager.snapshot == nil &&
                harness.manager.onlineStatus == .offlinePolicy,
            "offline policy makes zero route-provider calls"
        )

        harness.settings.setUseWatchCellularConnection(true)
        harness.provider.outcomes = [.success(route())]
        harness.manager.startOnline(destination: favorite())
        harness.settings.setUseWatchCellularConnection(false)
        await settle()
        expect(
            harness.provider.requests.isEmpty,
            "turning policy off before task execution prevents the request"
        )

        let offlineHarness = try Harness(network: .available)
        defer { offlineHarness.cleanup() }
        let offlineRoute = route(provider: RouteProviderPolicyV1.importedGPX)
        let archive = try NavigationRouteArchiveV1.create(
            route: offlineRoute,
            purpose: .offlineNavigation
        )
        _ = try offlineHarness.library.install(
            try archive.encoded(purpose: .offlineNavigation),
            expectedIdentity: WatchRouteIdentityV1(archive: archive)
        )
        let far = CLLocation(latitude: 0.004, longitude: 0)
        offlineHarness.location.latestLocation = far
        offlineHarness.manager.startInstalledRoute(routeID: offlineRoute.id)
        offlineHarness.location.emit(CLLocation(latitude: 0.0041, longitude: 0))
        offlineHarness.settings.setUseWatchCellularConnection(true)
        offlineHarness.network.send(.unavailable)
        offlineHarness.manager.recalculateOnlineRoute()
        await settle()
        guard case .awaitingStartConfirmation = offlineHarness.manager.state else {
            fatalError("a second fix bypassed confirmation")
        }
        expect(offlineHarness.device.updates.isEmpty && offlineHarness.provider.requests.isEmpty,
               "no guidance or provider request while pending")
        offlineHarness.manager.startAnyway()
        let journal = try offlineHarness.journal.load(now: Date())
        expect(offlineHarness.device.updates.count == 1 && journal?.identity == WatchRouteIdentityV1(archive: archive),
               "explicit acceptance activates and checkpoints once")
        offlineHarness.settings.setUseWatchCellularConnection(false)
        offlineHarness.network.send(.available)
        offlineHarness.location.latestLocation = CLLocation(latitude: 0, longitude: 0)
        offlineHarness.manager.startOffline(routeID: offlineRoute.id)
        await settle()
        let base = Date()
        for offset in 1...3 {
            offlineHarness.location.emit(CLLocation(
                coordinate: CLLocationCoordinate2D(
                    latitude: 0.001,
                    longitude: 0.0002
                ),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                course: 0,
                speed: 5,
                timestamp: base.addingTimeInterval(Double(offset))
            ))
        }
        await settle()
        expect(
            offlineHarness.provider.requests.isEmpty &&
                offlineHarness.manager.snapshot?.offRouteDistanceMeters != nil,
            "offline deviation never invokes a provider"
        )
        offlineHarness.settings.setUseWatchCellularConnection(true)
        offlineHarness.manager.recalculateOnlineRoute()
        await settle()
        let retained = try offlineHarness.journal.load(now: Date())
        expect(offlineHarness.provider.requests.isEmpty && retained?.identity == WatchRouteIdentityV1(archive: archive),
               "enabling routing on a saved ride keeps the original route")
    }

    private static func testExplicitOfflineIntentSurvivesPolicyAndNetworkChanges()
        async throws {
        let clock = TestClock()
        let harness = try Harness(network: .unavailable, now: { clock.now })
        defer { harness.cleanup() }

        let saved = route(
            provider: RouteProviderPolicyV1.importedGPX,
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            points: [
                RouteCoordinateV1(latitude: 0, longitude: 0),
                RouteCoordinateV1(latitude: 0, longitude: 0.009),
            ],
            distanceMeters: 1_002
        )
        let savedArchive = try NavigationRouteArchiveV1.create(
            route: saved,
            createdAt: clock.now,
            purpose: .offlineNavigation
        )
        _ = try harness.library.install(
            try savedArchive.encoded(purpose: .offlineNavigation, now: clock.now),
            expectedIdentity: WatchRouteIdentityV1(archive: savedArchive)
        )

        let stravaReference = RouteSourceReferenceV1(
            providerID: RouteProviderPolicyV1.strava.providerID,
            externalRouteID: "123456",
            canonicalURL: "https://www.strava.com/routes/123456"
        )
        let stravaPoints = [
            RouteCoordinateV1(latitude: 0, longitude: 0),
            RouteCoordinateV1(latitude: 0, longitude: 0.009),
        ]
        let stravaRoute = NavigationRouteV1(
            id: UUID(uuidString: "22222222-3333-4444-5555-666666666666")!,
            revision: 1,
            provider: RouteProviderPolicyV1.strava,
            sourceReference: stravaReference,
            localeIdentifier: "en_US",
            transportType: .cycling,
            source: RouteEndpointV1(coordinate: stravaPoints[0], label: "Start"),
            destination: RouteEndpointV1(coordinate: stravaPoints[1], label: "Finish"),
            bounds: RouteBoundsV1.enclosing(stravaPoints)!,
            distanceMeters: 1_002,
            expectedTravelTimeSeconds: 200,
            name: "Strava saved route",
            points: stravaPoints,
            steps: [NavigationRouteStepV1(
                id: 1,
                geometryStartIndex: 0,
                geometryEndIndex: 1,
                instruction: "Arrive",
                maneuver: .arrive,
                distanceMeters: 1_002
            )],
            normalizationVersion: 1
        )
        let stravaArchive = try NavigationRouteArchiveV1.create(
            route: stravaRoute,
            createdAt: clock.now,
            deleteAfter: clock.now.addingTimeInterval(
                RouteProviderPolicyV1.stravaRouteMaximumRetentionSeconds
            ),
            purpose: .offlineNavigation
        )
        _ = try harness.library.install(
            try stravaArchive.encoded(purpose: .offlineNavigation, now: clock.now),
            expectedIdentity: WatchRouteIdentityV1(archive: stravaArchive)
        )

        let detours = TestDetourProvider()
        harness.manager.detourProviders = detours
        harness.provider.outcomes = [
            .success(reroutedRoute()),
        ]

        func fix(
            _ latitude: Double,
            _ longitude: Double,
            course: Double = 90,
            speed: Double = 5,
            at timestamp: Date? = nil
        ) -> CLLocation {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                course: course,
                speed: speed,
                timestamp: timestamp ?? clock.now
            )
        }

        // 1. Saved GPX ride started via explicit startOffline while far from
        // start: policy/network changes during awaitingStartConfirmation and
        // stale startAnyway() waitingForLocation must not override offline intent.
        harness.location.latestLocation = fix(0.004, 0)
        harness.manager.startOffline(routeID: saved.id)
        guard case .awaitingStartConfirmation = harness.manager.state else {
            fatalError("far explicit offline start requires confirmation")
        }
        harness.settings.setUseWatchCellularConnection(true)
        harness.network.send(.available)
        await settle()
        expect(
            harness.manager.onlineStatus == .offlinePolicy,
            "policy becoming onlineAllowed while awaitingStartConfirmation keeps explicit offline status"
        )
        clock.now.addTimeInterval(15)
        harness.manager.startAnyway()
        expect(
            harness.manager.state == .waitingForLocation(routeID: saved.id) &&
                harness.manager.isWaitingForFreshStartLocation,
            "stale Start Anyway on explicit offline ride waits for a fresh fix"
        )
        harness.settings.setUseWatchCellularConnection(false)
        harness.settings.setUseWatchCellularConnection(true)
        harness.network.send(.unavailable)
        harness.network.send(.available)
        await settle()
        expect(
            harness.manager.onlineStatus == .offlinePolicy,
            "policy/network toggles while waitingForLocation keep explicit offline status"
        )
        harness.location.emit(fix(0.004, 0))
        await settle()
        let savedJournal = try harness.journal.load(now: clock.now)
        expect(
            harness.manager.snapshot?.mode == .offline &&
                harness.manager.onlineStatus == .offlinePolicy &&
                savedJournal?.mode == .offline,
            "explicit offline saved ride activates and checkpoints in offline mode despite onlineAllowed policy"
        )

        // 2. Saved Strava ride started via explicit startOffline with no cached
        // fix (waitingForLocation): policy becoming onlineAllowed and network
        // becoming available both while pending and after activation must keep
        // the ride offline with no detour or provider requests.
        _ = harness.manager.stopNavigation()
        harness.settings.setUseWatchCellularConnection(false)
        harness.network.send(.unavailable)
        harness.location.latestLocation = nil
        harness.manager.startOffline(routeID: stravaRoute.id)
        expect(
            harness.manager.state == .waitingForLocation(routeID: stravaRoute.id) &&
                harness.manager.onlineStatus == .offlinePolicy,
            "explicit offline Strava start begins pending in offline mode"
        )
        harness.settings.setUseWatchCellularConnection(true)
        harness.network.send(.available)
        await settle()
        expect(
            harness.manager.onlineStatus == .offlinePolicy,
            "policy/network becoming online while pending in waitingForLocation keeps explicit offline intent"
        )
        clock.now.addTimeInterval(2)
        harness.location.emit(fix(0, 0))
        await settle()
        let stravaJournal = try harness.journal.load(now: clock.now)
        expect(
            harness.manager.snapshot?.mode == .offline &&
                harness.manager.onlineStatus == .offlinePolicy &&
                !harness.manager.canRecalculateOnline &&
                stravaJournal?.mode == .offline,
            "explicit offline Strava ride activates offline with journal mode offline"
        )
        for step in 1...20 {
            clock.now.addTimeInterval(2)
            harness.location.emit(fix(0, Double(step) * 0.00009))
        }
        for step in 1...10 {
            clock.now.addTimeInterval(2)
            harness.location.emit(
                fix(min(0.0006, Double(step) * 0.00012), 0.0018 + Double(step) * 0.0001, course: 45)
            )
        }
        await settle()
        expect(
            detours.queries.isEmpty &&
                harness.provider.requests.isEmpty &&
                harness.manager.snapshot?.mode == .offline &&
                harness.manager.detourPhase == .unavailable(.offline),
            "explicit offline ride never requests online detours when off-route"
        )
        harness.settings.setUseWatchCellularConnection(false)
        harness.settings.setUseWatchCellularConnection(true)
        harness.network.send(.unavailable)
        harness.network.send(.available)
        harness.manager.recalculateOnlineRoute()
        for step in 1...4 {
            clock.now.addTimeInterval(2)
            harness.location.emit(fix(0.0006, 0.0028 + Double(step) * 0.0002))
        }
        await settle()
        expect(
            detours.queries.isEmpty &&
                harness.provider.requests.isEmpty &&
                harness.manager.snapshot?.routeID == stravaRoute.id &&
                harness.manager.snapshot?.mode == .offline &&
                harness.manager.onlineStatus == .offlinePolicy &&
                harness.manager.detourPhase == .unavailable(.offline),
            "later settings and network changes never enable detours or reroutes on an explicit offline ride"
        )

        // 3. Contrast: stopping clears explicit offline intent, and a
        // policy-selected startInstalledRoute that starts offline under
        // offlineOnly reacts when policy later becomes onlineAllowed (both
        // while waitingForLocation and while awaitingStartConfirmation).
        _ = harness.manager.stopNavigation()
        harness.settings.setUseWatchCellularConnection(false)
        harness.network.send(.unavailable)
        clock.now.addTimeInterval(2)
        harness.location.latestLocation = fix(0.004, 0)
        harness.manager.startInstalledRoute(routeID: saved.id)
        guard case .awaitingStartConfirmation = harness.manager.state else {
            fatalError("far policy-selected start requires confirmation")
        }
        expect(
            harness.manager.onlineStatus == .offlinePolicy,
            "policy-selected start starts offline while policy is offlineOnly"
        )
        harness.settings.setUseWatchCellularConnection(true)
        await settle()
        expect(
            harness.manager.onlineStatus == .continuingCachedRoute,
            "policy-selected pending start reacts to onlineAllowed while network is unavailable"
        )
        harness.network.send(.available)
        await settle()
        expect(
            harness.manager.onlineStatus == .online,
            "policy-selected pending start reacts when network becomes available"
        )
        harness.manager.startAnyway()
        await settle()
        expect(
            harness.manager.snapshot?.mode == .online &&
                harness.manager.onlineStatus == .online,
            "policy-selected start activates in online mode after policy change"
        )

        // Policy-selected saved ride started under offlineOnly while
        // waitingForLocation also enables detours when policy turns onlineAllowed.
        _ = harness.manager.stopNavigation()
        harness.settings.setUseWatchCellularConnection(false)
        harness.network.send(.available)
        clock.now.addTimeInterval(2)
        harness.location.latestLocation = nil
        harness.manager.startInstalledRoute(routeID: saved.id)
        harness.settings.setUseWatchCellularConnection(true)
        await settle()
        clock.now.addTimeInterval(2)
        harness.location.emit(fix(0, 0))
        for step in 1...20 {
            clock.now.addTimeInterval(2)
            harness.location.emit(fix(0, Double(step) * 0.00009))
        }
        for step in 1...10 {
            clock.now.addTimeInterval(2)
            harness.location.emit(
                fix(min(0.0006, Double(step) * 0.00012), 0.0018 + Double(step) * 0.0001, course: 45)
            )
        }
        await settle()
        expect(
            detours.queries.count == 1 && harness.manager.detourPhase == .requesting,
            "policy-selected saved ride reacts to onlineAllowed before activation and requests a bike detour"
        )
    }

    private static func testStaleStartAnywayRequestsFreshFixAndWaits() async throws {
        let clock = TestClock()
        let harness = try Harness(network: .available, now: { clock.now })
        defer { harness.cleanup() }
        let offlineRoute = route(provider: RouteProviderPolicyV1.importedGPX)
        let archive = try NavigationRouteArchiveV1.create(
            route: offlineRoute,
            createdAt: clock.now,
            purpose: .offlineNavigation
        )
        _ = try harness.library.install(
            try archive.encoded(purpose: .offlineNavigation, now: clock.now),
            expectedIdentity: WatchRouteIdentityV1(archive: archive)
        )
        func location(latitude: Double, at timestamp: Date) -> CLLocation {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: 0),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                course: 0,
                speed: 0,
                timestamp: timestamp
            )
        }
        let initialFar = location(latitude: 0.004, at: clock.now)
        harness.location.latestLocation = initialFar
        harness.manager.startInstalledRoute(routeID: offlineRoute.id)
        guard case .awaitingStartConfirmation = harness.manager.state else {
            fatalError("far start should require confirmation")
        }

        // Rider stays stationary for >10 s so the cached fix becomes stale.
        clock.now = clock.now.addingTimeInterval(15)
        harness.manager.startAnyway()
        expect(
            harness.manager.state == .waitingForLocation(routeID: offlineRoute.id) &&
                harness.manager.isWaitingForFreshStartLocation,
            "tapping Start Anyway on a stale fix transitions to the waiting state"
        )
        expect(
            harness.location.freshLocationRequestCount == 1 &&
                harness.device.updates.isEmpty &&
                harness.manager.snapshot == nil,
            "stale Start Anyway requests a fresh fix instead of activating with a >10 s fix"
        )

        // Another >10 s stale fix must still be rejected.
        harness.location.emit(
            location(latitude: 0.004, at: clock.now.addingTimeInterval(-11))
        )
        expect(
            harness.manager.state == .waitingForLocation(routeID: offlineRoute.id) &&
                harness.device.updates.isEmpty,
            "10 s live freshness limit still rejects stale fixes while waiting"
        )

        // Once a fresh fix arrives, navigation activates without re-prompting.
        harness.location.emit(location(latitude: 0.004, at: clock.now))
        let journal = try harness.journal.load(now: clock.now)
        expect(
            harness.manager.state == .navigating(routeID: offlineRoute.id) &&
                !harness.manager.isWaitingForFreshStartLocation &&
                harness.device.updates.count == 1 &&
                harness.manager.snapshot?.routeID == offlineRoute.id &&
                journal?.identity == WatchRouteIdentityV1(archive: archive),
            "fresh fix after stale Start Anyway activates without asking for confirmation again"
        )

        // Cancelling while waiting resets the confirmation flag for future starts.
        _ = harness.manager.stopNavigation()
        clock.now = clock.now.addingTimeInterval(2)
        harness.location.latestLocation = location(latitude: 0.004, at: clock.now)
        harness.manager.startInstalledRoute(routeID: offlineRoute.id)
        guard case .awaitingStartConfirmation = harness.manager.state else {
            fatalError("a later far start must still ask for confirmation")
        }
        clock.now = clock.now.addingTimeInterval(15)
        harness.manager.startAnyway()
        expect(harness.manager.isWaitingForFreshStartLocation,
               "stale Start Anyway enters fresh-fix waiting state")
        _ = harness.manager.stopNavigation()
        expect(!harness.manager.isWaitingForFreshStartLocation,
               "cancelling clears the fresh-start waiting state")
        clock.now = clock.now.addingTimeInterval(2)
        harness.location.latestLocation = location(latitude: 0.004, at: clock.now)
        harness.manager.startInstalledRoute(routeID: offlineRoute.id)
        guard case .awaitingStartConfirmation = harness.manager.state else {
            fatalError("cancelling a waiting start must not bypass confirmation next time")
        }
    }

    private static func testSavedRouteDetourStopsWhenOnlineRoutingTurnsOff() async throws {
        let clock = TestClock()
        let harness = try Harness(network: .available, now: { clock.now })
        defer { harness.cleanup() }
        harness.settings.setUseWatchCellularConnection(true)
        let saved = route(
            provider: RouteProviderPolicyV1.importedGPX,
            points: [
                RouteCoordinateV1(latitude: 0, longitude: 0),
                RouteCoordinateV1(latitude: 0, longitude: 0.009),
            ],
            distanceMeters: 1_002
        )
        let archive = try NavigationRouteArchiveV1.create(route: saved, purpose: .offlineNavigation)
        _ = try harness.library.install(
            try archive.encoded(purpose: .offlineNavigation),
            expectedIdentity: WatchRouteIdentityV1(archive: archive)
        )
        let detours = TestDetourProvider()
        harness.manager.detourProviders = detours
        harness.manager.startInstalledRoute(routeID: saved.id)
        await settle()

        func ride(_ latitude: Double, _ longitude: Double, course: Double) {
            clock.now.addTimeInterval(2)
            harness.location.emit(CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                course: course,
                speed: 5,
                timestamp: clock.now
            ))
        }
        // 200 m along the saved route, then 67 m north of it riding on east.
        for step in 0...20 { ride(0, Double(step) * 0.00009, course: 90) }
        for step in 1...10 {
            ride(min(0.0006, Double(step) * 0.00012), 0.0018 + Double(step) * 0.0001, course: 45)
        }
        await settle()
        expect(
            detours.queries.count == 1 && harness.manager.detourPhase == .requesting,
            "leaving an installed GPX route with online routing asks for a bike detour"
        )

        let cancelsBefore = detours.cancelCount
        harness.settings.setUseWatchCellularConnection(false)
        await settle()
        expect(
            detours.cancelCount > cancelsBefore &&
                harness.manager.detourPhase == .unavailable(.offline),
            "turning online routing off cancels the in-flight detour request"
        )
        for step in 1...8 { ride(0.0006, 0.0028 + Double(step) * 0.0002, course: 90) }
        harness.network.send(.available)
        await settle()
        expect(
            detours.queries.count == 1,
            "no detour request goes out while online routing is off, whatever the network does"
        )

        harness.settings.setUseWatchCellularConnection(true)
        await settle()
        expect(
            detours.queries.count == 2 && harness.manager.detourPhase == .requesting,
            "turning online routing back on asks again"
        )
        let target = detours.queries.last!.rejoin
        let origin = RouteCoordinateV1(latitude: 0.0006, longitude: 0.0044)
        let leg = route(id: UUID(), points: [origin, target],
                        distanceMeters: NavigationGeometryV1.distance(from: origin, to: target))
        detours.resolve(leg)
        await settle()
        let before = harness.manager.snapshot
        harness.network.send(.unavailable)
        await settle()
        let trip = harness.manager.snapshot
        let tail = NavigationGeometryV1.distance(from: target, to: saved.points.last!)
        expect(trip == before && trip?.routeID == leg.id && harness.device.updates.last?.routeID == leg.id &&
               abs((trip?.routeRemainingDistanceMeters ?? 0) - leg.distanceMeters - tail) < 3,
               "path changes preserve the active cue, window and full trip distance")
    }

    private static func testAdvisoryNetworkAndPolicyGeneration() async throws {
        let harness = try Harness(network: .unavailable)
        defer { harness.cleanup() }
        harness.settings.setUseWatchCellularConnection(true)
        harness.provider.outcomes = [.success(route())]
        harness.manager.startOnline(destination: favorite())
        await settle()
        expect(
            harness.provider.requests.count == 1 &&
                harness.manager.snapshot?.routeID == route().id,
            "explicit online routing may succeed despite advisory no-path state"
        )
        let loadedRouteID = harness.manager.snapshot?.routeID
        let initial = harness.manager.snapshot
        let cachedFix = harness.location.latestLocation
        for (age, accuracy) in [(1.0, 5.0), (0, 101), (-8, 5)] {
            harness.location.emit(CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0.001),
                altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                course: 90, speed: 5, timestamp: Date().addingTimeInterval(-age)
            ))
        }
        harness.location.latestLocation = cachedFix
        expect(harness.manager.snapshot == initial, "reordered, inaccurate and future fixes cannot advance guidance")
        harness.network.send(.unavailable)
        expect(
            harness.manager.snapshot?.routeID == loadedRouteID &&
                harness.manager.snapshot?.mode == .onlineUsingCachedRoute,
            "network loss preserves the active route"
        )
        let callsBeforeToggle = harness.provider.requests.count
        harness.settings.setUseWatchCellularConnection(false)
        expect(
            harness.manager.snapshot?.routeID == loadedRouteID &&
                harness.manager.snapshot?.mode == .offline &&
                harness.manager.onlineStatus == .offlinePolicy,
            "turning policy off keeps the loaded route"
        )
        harness.settings.setUseWatchCellularConnection(true)
        await settle()
        expect(
            harness.provider.requests.count == callsBeforeToggle,
            "turning policy on does not immediately replace the route"
        )

        _ = harness.manager.stopNavigation()
        harness.provider.outcomes = [.pending]
        harness.manager.startOnline(destination: favorite())
        await settle()
        expect(
            harness.provider.pendingContinuation != nil,
            "the fake provider has an in-flight request"
        )
        harness.settings.setUseWatchCellularConnection(false)
        harness.provider.resolvePending(with: .success(route()))
        await settle()
        expect(
            harness.manager.snapshot == nil &&
                harness.manager.onlineStatus == .offlinePolicy,
            "a late result from the previous policy generation is rejected"
        )
    }

    private static func testRerouteFailurePreservesLoadedRoute() async throws {
        let harness = try Harness(network: .available)
        defer { harness.cleanup() }
        harness.settings.setUseWatchCellularConnection(true)
        harness.provider.outcomes = [
            .success(route()),
            .failure(TestProviderError.unavailable),
        ]
        harness.manager.startOnline(destination: favorite())
        await settle()
        let routeID = harness.manager.snapshot?.routeID
        let base = Date()
        for offset in 1...3 {
            harness.location.emit(CLLocation(
                coordinate: CLLocationCoordinate2D(
                    latitude: 0.001,
                    longitude: 0.0002
                ),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                course: 0,
                speed: 5,
                timestamp: base.addingTimeInterval(Double(offset))
            ))
        }
        await settle()
        expect(
            harness.provider.requests.count == 2 &&
                harness.manager.snapshot?.routeID == routeID &&
                harness.manager.onlineStatus == .rerouteFailed,
            "failed rerouting retains the complete prior route"
        )
    }

    private static func testWatchLocalPolicyAuthority() throws {
        let suite = "watch-online-policy-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WatchNavigationSettingsStore(defaults: defaults)
        expect(
            !store.useWatchCellularConnection &&
                store.policy == .offlineOnly &&
                store.policyGeneration == 1,
            "missing preference always migrates to offline"
        )
        let generation = store.policyGeneration
        // Neither favorite sync nor a network-style callback has an API that
        // can mutate policy; receiving unrelated state leaves it unchanged.
        let favoriteStore = WatchFavoriteStore(defaults: defaults)
        favoriteStore.receiveApplicationContext(["network": "available"])
        expect(
            store.policy == .offlineOnly &&
                store.policyGeneration == generation,
            "environment callbacks cannot choose online policy"
        )
        store.setUseWatchCellularConnection(true)
        expect(
            store.policy == .onlineAllowed &&
                store.policyGeneration == generation + 1,
            "only the explicit setter changes policy and generation"
        )
        store.setUseWatchCellularConnection(true)
        expect(
            store.policyGeneration == generation + 1,
            "idempotent setting writes do not invalidate requests"
        )
        let restored = WatchNavigationSettingsStore(defaults: defaults)
        expect(
            restored.useWatchCellularConnection &&
                restored.policy == .onlineAllowed,
            "the Watch-local choice survives relaunch"
        )
    }

    private static func testFavoriteRevisionReconciliation() throws {
        let suite = "watch-online-favorites-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WatchFavoriteStore(defaults: defaults)
        let favorite = SyncedCoordinateFavoriteV1(
            id: UUID(
                uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
            )!,
            name: "Home",
            coordinate: RouteCoordinateV1(latitude: 1, longitude: 2)
        )
        let revisionTwo = CoordinateFavoritesEnvelopeV1(
            revision: 2,
            favorites: [favorite]
        )
        store.receiveApplicationContext([
            CoordinateFavoritesEnvelopeV1.applicationContextKey:
                try revisionTwo.encoded(),
        ])
        expect(
            store.revision == 2 && store.favorites == [favorite],
            "a newer coordinate favorite context is installed"
        )
        store.receiveApplicationContext([
            CoordinateFavoritesEnvelopeV1.applicationContextKey:
                try CoordinateFavoritesEnvelopeV1(
                    revision: 1,
                    favorites: []
                ).encoded(),
        ])
        expect(
            store.revision == 2 && store.favorites == [favorite],
            "stale application context cannot erase favorites"
        )
        store.receiveApplicationContext([
            CoordinateFavoritesEnvelopeV1.applicationContextKey:
                try CoordinateFavoritesEnvelopeV1(
                    revision: 2,
                    favorites: []
                ).encoded(),
        ])
        expect(
            store.lastSyncError == "favorite_revision_conflict" &&
                store.favorites == [favorite],
            "same-revision equivocation is rejected"
        )
        let restored = WatchFavoriteStore(defaults: defaults)
        expect(
            restored.revision == 2 && restored.favorites == [favorite],
            "coordinate favorites survive Watch relaunch"
        )
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        guard condition() else { fatalError("FAILED: \(message)") }
    }

    private static func favorite() -> SyncedCoordinateFavoriteV1 {
        SyncedCoordinateFavoriteV1(
            id: UUID(
                uuidString: "aaaaaaaa-1111-2222-3333-bbbbbbbbbbbb"
            )!,
            name: "Finish",
            coordinate: RouteCoordinateV1(latitude: 0, longitude: 0.001)
        )
    }

    private static func route(
        provider: RouteProviderMetadataV1? = nil,
        id: UUID = UUID(uuidString: "cccccccc-1111-2222-3333-dddddddddddd")!,
        points: [RouteCoordinateV1] = [
            RouteCoordinateV1(latitude: 0, longitude: 0),
            RouteCoordinateV1(latitude: 0, longitude: 0.001),
        ],
        distanceMeters: Double = 111
    ) -> NavigationRouteV1 {
        let provider = provider ?? RouteProviderPolicyV1.mapKit
        return NavigationRouteV1(
            id: id,
            revision: 1,
            provider: provider,
            localeIdentifier: "en_US",
            transportType: .cycling,
            source: RouteEndpointV1(coordinate: points[0], label: "Start"),
            destination: RouteEndpointV1(
                coordinate: points[1],
                label: "Finish"
            ),
            bounds: RouteBoundsV1.enclosing(points)!,
            distanceMeters: distanceMeters,
            expectedTravelTimeSeconds: 30,
            name: "Online route",
            points: points,
            steps: [NavigationRouteStepV1(
                id: 1,
                geometryStartIndex: 0,
                geometryEndIndex: 1,
                instruction: "Arrive",
                maneuver: .arrive,
                distanceMeters: distanceMeters
            )],
            normalizationVersion: 1
        )
    }

    /// A replacement that starts where `emitOffRoute` leaves the rider.
    private static func reroutedRoute() -> NavigationRouteV1 {
        route(
            id: UUID(uuidString: "cccccccc-1111-2222-3333-eeeeeeeeeeee")!,
            points: [
                RouteCoordinateV1(latitude: 0.001, longitude: 0.0002),
                RouteCoordinateV1(latitude: 0, longitude: 0.001),
            ],
            distanceMeters: 142
        )
    }

    /// About 111 m north of `route()`, enough samples to count as off route.
    private static func emitOffRoute(_ harness: Harness) {
        let base = Date()
        for offset in 1...3 {
            harness.location.emit(CLLocation(
                coordinate: CLLocationCoordinate2D(
                    latitude: 0.001,
                    longitude: 0.0002
                ),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                course: 0,
                speed: 5,
                timestamp: base.addingTimeInterval(Double(offset))
            ))
        }
    }

    /// A MapKit directions failure as watchOS reports it; the user-info key
    /// is spelled out here so a typo in the provider fails the tests.
    private static func directionsError(_ code: Int) -> NSError {
        NSError(
            domain: MKErrorDomain,
            code: Int(MKError.Code.serverFailure.rawValue),
            userInfo: ["MKDirectionsErrorCode": code]
        )
    }

    private static func sameFailure(_ lhs: Error, _ rhs: Error) -> Bool {
        let lhs = lhs as NSError
        let rhs = rhs as NSError
        return lhs.domain == rhs.domain && lhs.code == rhs.code &&
            lhs.userInfo["MKDirectionsErrorCode"] as? Int ==
                rhs.userInfo["MKDirectionsErrorCode"] as? Int
    }

    private static func routeFailure(
        of provider: WatchOnlineRouteProvider,
        _ request: NavigationRouteRequestV1
    ) async -> Error? {
        do {
            _ = try await provider.routes(for: request)
            return nil
        } catch {
            return error
        }
    }

    /// Burj Khalifa toward Dubai Marina, where Apple Maps has no cycling
    /// directions.
    private static func providerRequest(
        alternatives: Bool = false
    ) -> NavigationRouteRequestV1 {
        NavigationRouteRequestV1(
            source: RouteEndpointV1(
                coordinate: RouteCoordinateV1(
                    latitude: 25.1972,
                    longitude: 55.2744
                ),
                label: "Current Location"
            ),
            destination: RouteEndpointV1(
                coordinate: RouteCoordinateV1(
                    latitude: 25.1950,
                    longitude: 55.2715
                ),
                label: "Finish"
            ),
            localeIdentifier: "en_US",
            transportType: .cycling,
            requestAlternatives: alternatives
        )
    }

    private static func settle() async {
        for _ in 0..<12 { await Task.yield() }
    }
}

private enum TestProviderError: Error {
    case unavailable
}

@MainActor
private final class TestOnlineProvider: NavigationRouteProvider {
    enum Outcome {
        case success(NavigationRouteV1, notice: String? = nil)
        case failure(Error)
        case pending
    }

    let metadata = RouteProviderPolicyV1.mapKit
    var outcomes: [Outcome] = []
    var requests: [NavigationRouteRequestV1] = []
    var pendingContinuation:
        CheckedContinuation<[NavigationRouteOptionV1], Error>?
    private(set) var cancellationCount = 0

    func routes(
        for request: NavigationRouteRequestV1
    ) async throws -> [NavigationRouteOptionV1] {
        requests.append(request)
        guard !outcomes.isEmpty else { throw TestProviderError.unavailable }
        switch outcomes.removeFirst() {
        case .success(let route, let notice):
            return [NavigationRouteOptionV1(route: route, notice: notice)]
        case .failure(let error):
            throw error
        case .pending:
            return try await withCheckedThrowingContinuation {
                pendingContinuation = $0
            }
        }
    }

    func cancel() {
        cancellationCount += 1
    }

    func resolvePending(
        with result: Result<NavigationRouteV1, Error>
    ) {
        let continuation = pendingContinuation
        pendingContinuation = nil
        switch result {
        case .success(let route):
            continuation?.resume(returning: [
                NavigationRouteOptionV1(route: route, notice: nil),
            ])
        case .failure(let error): continuation?.resume(throwing: error)
        }
    }
}

/// Stands in for MapKit behind `WatchOnlineRouteProvider`.
@MainActor
private final class TestDirectionsFactory {
    enum Outcome {
        case routes([MKRoute])
        case failure(Error)
        case pending
    }

    var outcomes: [Outcome] = []
    private(set) var requests: [MKDirections.Request] = []
    private(set) var tasks: [TestDirections] = []

    func make(
        _ request: MKDirections.Request
    ) -> any WatchDirectionsCalculating {
        requests.append(request)
        let task = TestDirections(
            outcome: outcomes.isEmpty
                ? .failure(TestProviderError.unavailable)
                : outcomes.removeFirst()
        )
        tasks.append(task)
        return task
    }
}

@MainActor
private final class TestDirections: WatchDirectionsCalculating {
    private let outcome: TestDirectionsFactory.Outcome
    private var continuation: CheckedContinuation<[MKRoute], Error>?
    private(set) var isCancelled = false

    init(outcome: TestDirectionsFactory.Outcome) {
        self.outcome = outcome
    }

    func calculate() async throws -> [MKRoute] {
        switch outcome {
        case .routes(let routes):
            return routes
        case .failure(let error):
            throw error
        case .pending:
            return try await withCheckedThrowingContinuation {
                continuation = $0
            }
        }
    }

    /// Like MapKit, cancelling does not end a pending calculation.
    func cancel() {
        isCancelled = true
    }

    func resolve(_ result: Result<[MKRoute], Error>) {
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }
}

/// One step along three points near Burj Khalifa, with MapKit's car time.
private nonisolated final class TestMapKitRoute: MKRoute {
    private let storedPolyline: MKPolyline
    private let storedSteps: [MKRoute.Step]
    private let storedDistance: CLLocationDistance
    private let storedHasHighways: Bool
    private let storedHasTolls: Bool
    private let storedName: String
    private let storedAdvisories: [String]

    init(
        distance: CLLocationDistance = 380,
        highways: Bool = false,
        tolls: Bool = false,
        name: String = "Test route",
        advisories: [String] = []
    ) {
        let coordinates = [
            CLLocationCoordinate2D(latitude: 25.1972, longitude: 55.2744),
            CLLocationCoordinate2D(latitude: 25.1961, longitude: 55.2730),
            CLLocationCoordinate2D(latitude: 25.1950, longitude: 55.2715),
        ]
        storedPolyline = MKPolyline(
            coordinates: coordinates,
            count: coordinates.count
        )
        storedSteps = [
            TestMapKitRouteStep(polyline: storedPolyline, distance: distance),
        ]
        storedDistance = distance
        storedHasHighways = highways
        storedHasTolls = tolls
        storedName = name
        storedAdvisories = advisories
        super.init()
    }

    override var steps: [MKRoute.Step] { storedSteps }
    override var polyline: MKPolyline { storedPolyline }
    override var distance: CLLocationDistance { storedDistance }
    override var expectedTravelTime: TimeInterval { 120 }
    override var name: String { storedName }
    override var hasHighways: Bool { storedHasHighways }
    override var hasTolls: Bool { storedHasTolls }
    override var advisoryNotices: [String] { storedAdvisories }
}

private nonisolated final class TestMapKitRouteStep: MKRoute.Step {
    private let storedPolyline: MKPolyline
    private let storedDistance: CLLocationDistance

    init(polyline: MKPolyline, distance: CLLocationDistance) {
        storedPolyline = polyline
        storedDistance = distance
        super.init()
    }

    override var instructions: String { "Arrive at destination" }
    override var polyline: MKPolyline { storedPolyline }
    override var distance: CLLocationDistance { storedDistance }
}

@MainActor
private final class TestNavigationLocation:
    WatchNavigationLocationProviding {
    var latestLocation: CLLocation?
    private(set) var freshLocationRequestCount = 0
    private var handler: (@MainActor ([CLLocation]) -> Void)?

    init() {
        latestLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0),
            altitude: 0,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: 0,
            speed: 5,
            timestamp: Date()
        )
    }

    func requestAuthorizationIfNeeded() {}

    func requestFreshLocation() {
        freshLocationRequestCount += 1
    }

    func setNavigationConsumer(
        active: Bool,
        handler: (@MainActor ([CLLocation]) -> Void)?
    ) {
        self.handler = active ? handler : nil
    }

    func emit(_ location: CLLocation) {
        latestLocation = location
        handler?([location])
    }
}

@MainActor
private final class TestNavigationDeviceLink: WatchNavigationDeviceLinking {
    private(set) var demand = false
    private(set) var updates: [NavigationSnapshotV1] = []

    func setNavigationDemand(_ active: Bool) { demand = active }
    func updateNavigation(
        location: NavigationLocationSampleV1,
        snapshot: NavigationSnapshotV1
    ) {
        updates.append(snapshot)
    }
    func endNavigationDemandAfterClearing() { demand = false }
}

@MainActor
private final class TestNetworkMonitor: WatchNetworkAvailabilityProviding {
    private let subject: CurrentValueSubject<WatchNetworkAvailabilityV1, Never>
    var availability: WatchNetworkAvailabilityV1 { subject.value }
    var availabilityPublisher:
        AnyPublisher<WatchNetworkAvailabilityV1, Never> {
        subject.eraseToAnyPublisher()
    }

    init(_ availability: WatchNetworkAvailabilityV1) {
        subject = CurrentValueSubject(availability)
    }

    func start() {}
    func send(_ availability: WatchNetworkAvailabilityV1) {
        subject.send(availability)
    }
}

@MainActor
private final class TestClock {
    var now = Date()
}

/// Records detour queries and keeps each one in flight until cancelled.
@MainActor
private final class TestDetourProvider: BicycleDetourProviding {
    private(set) var queries: [BicycleDetourQueryV1] = []
    private(set) var cancelCount = 0
    private var pending: CheckedContinuation<BicycleDetourOutcomeV1, Never>?

    func detour(for query: BicycleDetourQueryV1) async -> BicycleDetourOutcomeV1 {
        queries.append(query)
        return await withCheckedContinuation { pending = $0 }
    }

    func resolve(_ route: NavigationRouteV1) {
        pending?.resume(returning: .route(route))
        pending = nil
    }

    func cancel() {
        cancelCount += 1
        pending?.resume(returning: .cancelled)
        pending = nil
    }
}

@MainActor
private final class Harness {
    let root: URL
    let defaults: UserDefaults
    let settings: WatchNavigationSettingsStore
    let provider = TestOnlineProvider()
    let location = TestNavigationLocation()
    let device = TestNavigationDeviceLink()
    let network: TestNetworkMonitor
    let library: WatchRouteLibrary
    let journal: WatchNavigationJournalStore
    let manager: WatchNavigationManager
    private let suite: String

    init(
        network availability: WatchNetworkAvailabilityV1,
        now: @escaping () -> Date = Date.init
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "watch-online-manager-\(UUID().uuidString)",
            isDirectory: true
        )
        suite = "watch-online-manager-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        settings = WatchNavigationSettingsStore(defaults: defaults)
        network = TestNetworkMonitor(availability)
        library = WatchRouteLibrary(
            store: NavigationRouteFileStoreV1(
                rootDirectory: root.appendingPathComponent("routes"),
                limits: .watch
            ),
            defaults: defaults
        )
        journal = WatchNavigationJournalStore(
            fileURL: root.appendingPathComponent("journal.plist")
        )
        manager = WatchNavigationManager(
            routeLibrary: library,
            locationService: location,
            deviceLink: device,
            journalStore: journal,
            settingsStore: settings,
            onlineProvider: provider,
            networkMonitor: network,
            now: now
        )
    }

    func cleanup() {
        _ = manager.stopNavigation()
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
}
