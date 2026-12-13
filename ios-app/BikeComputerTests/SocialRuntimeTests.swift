import Combine
import CoreLocation
import Foundation

private func require(_ value: @autoclosure () -> Bool, _ message: String) {
    precondition(value(), message)
}

@MainActor
private final class SocketFixture: SocialSocket {
    /// Messages the test pushes into this live socket.
    var queue: [URLSessionWebSocketTask.Message]
    let drop: Bool
    private(set) var delivered = 0
    init(first: URLSessionWebSocketTask.Message? = nil, drop: Bool = false) { queue=first.map { [$0] } ?? [];self.drop=drop }
    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}
    func receive() async throws -> URLSessionWebSocketTask.Message {
        while queue.isEmpty {
            if drop { throw URLError(.networkConnectionLost) }
            try await Task.sleep(nanoseconds: 5_000_000)  // Ends when the live service resets.
        }
        delivered+=1
        return queue.removeFirst()
    }
}

@MainActor
private final class ProfileEditFixture {
    var generation = UUID()
    var version = 1
    var seenVersions: [Int] = []
    var name = "Chris"
    var notifications = true
    var held: CheckedContinuation<Void, Never>?
    var retiredEditRan = false
}

@MainActor
private final class RideFixture: SocialRideNetworking {
    var seconds=0.0
    var sequences:[Int]=[]
    var lastState:[String:Any]=[:]
    var serverStats=false
    var lostFirst=false,terminal=false,dropSocket=false,revoked=false
    var reads=0
    var leaseEpoch=0,acceptedSequence = -1
    var serverSharing=false
    var holdStart=false,holdStop=false
    var held:CheckedContinuation<Void,Never>?
    var stateFailures=0,socketDrops=0
    var roomID = "ride-1"
    var serverTime = 1000.0
    var customRiders: [[String: Any]]?
    var readStartOffsets: [Duration] = []
    var holdMessages = false, holdRead = false
    var heldMessages: CheckedContinuation<Void, Never>?
    var heldRead: CheckedContinuation<Void, Never>?
    var readFailure: SocialFailure?
    var mutations: [String] = []
    private(set) var sockets:[SocketFixture]=[]
    var snapshot:URLSessionWebSocketTask.Message { .data(try! JSONSerialization.data(withJSONObject:room)) }
    var room:[String:Any] {
        let ridersPayload: [[String: Any]] = customRiders ?? (dropSocket ? [["profile":["id":"friend","displayName":"Friend"],
            "latitude":1.0,"longitude":2.0,"capturedAt":serverTime,"receivedAt":serverTime,
            "horizontalAccuracy":5.0,"sequence":1,"age":0.0]] : [])
        return ["id":roomID,"owner":"owner","title":"Test","status":"active","expiresAt":100000.0,
         "route":[:],"members":[],"riders":ridersPayload,
         "sharing":serverSharing,"stats":serverStats,"epoch":"consent-\(leaseEpoch)","serverTime":serverTime,"sharingExpiresAt":15400.0]
    }
    func timedRequest(_ path: String, method: String, body: Data?, contentType: String, query: [URLQueryItem]) async throws -> SocialTimedResponse {
        let offset = (method == "GET" && !path.hasSuffix("/messages") && !readStartOffsets.isEmpty) ? readStartOffsets.removeFirst() : .zero
        let startedAt = ContinuousClock.now.advanced(by: offset)
        let data = try await request(path, method: method, body: body, contentType: contentType, query: query)
        return SocialTimedResponse(data: data, startedAt: startedAt)
    }
    func selected() throws -> SocialGroupRide {
        try JSONDecoder().decode(SocialGroupRide.self,from:JSONSerialization.data(withJSONObject:room))
    }
    /// A live snapshot as some server replica read it, possibly before a consent change.
    func snapshot(epoch:Int,sharing:Bool,serverTime:Double) -> URLSessionWebSocketTask.Message {
        var value=room;value["epoch"]="consent-\(epoch)";value["sharing"]=sharing;value["serverTime"]=serverTime
        return .data(try! JSONSerialization.data(withJSONObject:value))
    }
    func request(_ path:String,method:String,body:Data?,contentType:String,query:[URLQueryItem]) async throws -> Data {
        var result:[String:Any]=room
        if method != "GET" { mutations.append(path) }
        if path.hasSuffix("/consent") && method=="POST" {
            let payload=try JSONSerialization.jsonObject(with:body!) as! [String:Any]
            let location=payload["location"] as! Bool
            if (location && holdStart) || (!location && holdStop) {
                holdStart=false;holdStop=false
                await withCheckedContinuation { held=$0 }
            }
            guard payload["epoch"] as? String == "consent-\(leaseEpoch)" else { throw SocialFailure.server("consent_changed") }
            leaseEpoch+=1;acceptedSequence = -1;serverSharing=location;serverStats=payload["stats"] as? Bool ?? false;result=room
        } else if path.hasSuffix("/state") {
            let payload=try JSONSerialization.jsonObject(with:body!) as! [String:Any]
            lastState=payload
            sequences.append(payload["sequence"] as! Int)
            if terminal || !serverSharing || payload["epoch"] as? String != "consent-\(leaseEpoch)" { throw SocialFailure.server("sharing_disabled") }
            guard sequences.last! > acceptedSequence else { throw SocialFailure.server("stale_state") }
            if stateFailures>0 { stateFailures-=1;throw SocialFailure.server("service_unavailable") }
            acceptedSequence=sequences.last!
            if lostFirst && sequences.count==1 { throw URLError(.timedOut) }
            result=["accepted":sequences.last!]
        } else if path.hasSuffix("/messages") {
            result=["items":[]]
            if holdMessages {
                holdMessages = false
                result=["items":[["id":"old-message", "sender":"old-rider", "status":"waiting", "created":1000.0]]]
                await withCheckedContinuation { heldMessages = $0 }
            }
        }
        else if method=="GET" {
            reads+=1
            if holdRead {
                holdRead = false
                let failure = readFailure
                await withCheckedContinuation { heldRead = $0 }
                if let failure { throw failure }
            }
            if let readFailure { throw readFailure }
            if revoked && reads>1 { throw SocialFailure.server("membership_required") }
        }
        return try JSONSerialization.data(withJSONObject:result)
    }
    func socket(rideID:String) async throws -> any SocialSocket {
        let data=try JSONSerialization.data(withJSONObject:room)
        let socket:SocketFixture
        if socketDrops>0 { socketDrops-=1;socket=SocketFixture(drop:true) }
        else { socket=SocketFixture(first:dropSocket ? .data(data) : nil,drop:dropSocket) }
        sockets.append(socket)
        return socket
    }
}

@MainActor
private final class AuthFixture: SocialAuthenticating {
    var generation=UUID()
    var refreshes:[Bool]=[]
    var switchDuringToken = false
    var failure: SocialFailure?
    func token(forceRefresh:Bool) async throws -> String {
        if let failure { throw failure }
        if switchDuringToken { generation = UUID() }
        refreshes.append(forceRefresh);return forceRefresh ? "fresh" : "original"
    }
}

private final class HTTPFixture: @unchecked Sendable {
    let lock=NSLock()
    var requests:[URLRequest]=[]
    var failFirst=false
    var responseCode:String?
    var firstDelay: TimeInterval = 0
    var firstFinishedAt: ContinuousClock.Instant?
    func firstAttemptEnded() -> ContinuousClock.Instant? {
        lock.lock(); defer { lock.unlock() }
        return firstFinishedAt
    }
    func reset(failing:Bool, responseCode:String? = nil, firstDelay: TimeInterval = 0) {
        lock.lock();defer{lock.unlock()}
        requests=[];failFirst=failing;self.responseCode=responseCode
        self.firstDelay=firstDelay;firstFinishedAt=nil
    }
    func respond(_ request:URLRequest) throws -> (Int,Data) {
        let count: Int, shouldFail: Bool, code: String?, delay: TimeInterval
        lock.lock()
        requests.append(request)
        count = requests.count
        shouldFail = failFirst
        code = responseCode
        delay = count == 1 ? firstDelay : 0
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if count == 1 {
            lock.lock(); firstFinishedAt = ContinuousClock.now; lock.unlock()
        }
        if shouldFail && count==1 { throw URLError(.timedOut) }
        if let code { return (403,try JSONSerialization.data(withJSONObject:["code":code])) }
        return (count==1 ? 401 : 200,Data("{\"ok\":true}".utf8))
    }
}
private final class ProtocolFixture: URLProtocol, @unchecked Sendable {
    static let state=HTTPFixture()
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status:Int,data:Data
        do { (status,data)=try Self.state.respond(request) }
        catch { client?.urlProtocol(self,didFailWithError:error);return }
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:nil)!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
private final class LinkFixture: SocialRideNetworking {
    var generation = UUID()
    var failure: SocialFailure?
    var hold = false
    var held: CheckedContinuation<Void, Never>?
    func request(_ path: String, method: String, body: Data?, contentType: String, query: [URLQueryItem]) async throws -> Data {
        if let failure { throw failure }
        let response: [String: Any]
        if path == "shared/resolve" {
            response = ["id": "shared-route", "owner": "alice", "kind": "route", "revision": 1,
                        "title": "Alice's route", "visibility": "link", "body": ["archive": "private fixture geometry"]]
        } else { response = ["title": "Alice's ride", "route": ["archive": "private fixture geometry"]] }
        if hold { hold = false; await withCheckedContinuation { held = $0 } }
        return try JSONSerialization.data(withJSONObject: response)
    }
    func socket(rideID: String) async throws -> any SocialSocket { throw SocialFailure.unavailable }
}

@main
@MainActor
struct SocialRuntimeTests {
    static func wait(_ condition: () -> Bool) async throws {
        let deadline=Date().addingTimeInterval(3)
        while !condition() && Date()<deadline { try await Task.sleep(nanoseconds:5_000_000) }
        require(condition(),"asynchronous social condition reached its deadline")
    }
    static func automaticJoinSharing() async throws {
        let network = RideFixture()
        let live = LiveRideService(client: network, pollNanoseconds: 10_000_000)
        live.prepareLocation = { true }
        live.updateLocation(CLLocation(coordinate: .init(latitude: 1, longitude: 2), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: 4, timestamp: Date()))
        try await live.select(network.selected(), shareOnJoin: true)
        require(live.isSharing && network.serverStats, "explicit joining enables GPS and ride stats")
        try await wait { !network.lastState.isEmpty }
        require(network.lastState["speed"] != nil && network.lastState["distanceMeters"] != nil &&
                network.lastState["movingSeconds"] != nil && network.lastState["elapsedSeconds"] != nil,
                "default publication includes speed, distance, moving and elapsed time")
        try await live.select(network.selected())
        require(!live.isSharing && !network.serverSharing, "opening a room alone never restarts stopped sharing")
        // A relaunch uses the same viewing path as My Group Rides, with no join intent.
        live.reset()
        let restored = LiveRideService(client: network)
        restored.prepareLocation = { true }
        try await restored.select(network.selected())
        require(!restored.isSharing && !network.serverSharing, "reopening a remembered room after relaunch cannot mint sharing consent")
        try await restored.startSharing(stats: true)
        require(restored.isSharing && network.serverStats, "a separate explicit action can resume sharing")
        await restored.stopSharing(); restored.reset()
        live.prepareLocation = { false }
        try await live.select(network.selected(), shareOnJoin: true)
        require(live.ride != nil && !live.isSharing && live.error?.contains("joined") == true,
                "denied location keeps successful membership and explains the sharing failure")
        live.prepareLocation = { true }
        live.locationAuthorizationChanged(authorized: true)
        try await wait { live.isSharing }
        await live.stopSharing()
        live.locationAuthorizationChanged(authorized: true)
        require(!live.isSharing, "a later permission event never overrides explicit Stop sharing")
        live.reset()
        let store = SocialRideInvitationStore(store: SocialMemoryStore())
        let invitation = SocialRideInvitation(code: "same-capability-secret-123456789", previewID: "00000000-0000-4000-8000-000000000001")
        store.write(invitation, owner: "owner", ride: "ride")
        require(store.read(owner: "owner", ride: "ride") == invitation, "reopening restores the same invitation")
        require(store.read(owner: "another-owner", ride: "ride") == nil, "invites never cross accounts")
        let capability = try JSONDecoder().decode(SocialCapabilities.self, from: Data("{\"media\":true}".utf8))
        require(capability.media && !capability.invitePreviews, "old servers safely omit preview capability")
        require(!capability.friendSharing, "old servers keep direct friend sharing disabled")
        require(!capability.savedMapKitRoutes, "old servers keep Apple Maps sharing disabled until the backend supports it")
        let current = try JSONDecoder().decode(SocialCapabilities.self, from: Data("{\"routes\":true,\"savedMapKitRoutes\":true}".utf8))
        require(current.savedMapKitRoutes, "updated servers advertise saved Apple Maps route support")
        require(SocialLinkTarget(url: URL(string: "https://bicino.com/social/ride/00000000-0000-4000-8000-000000000001#capability-secret-123456789")!)?.kind == "ride", "preview links preserve native joining")
    }

    /// The phone stream has no Core Location distance filter, so a stop now
    /// delivers 1 Hz jittered fixes. They must not become shared ride stats.
    static func sharedRideProgressIgnoresStationaryJitter() {
        let base = Date()
        func fix(_ northMeters: Double, _ second: Int, speed: CLLocationSpeed) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 1.3 + northMeters / 111_000, longitude: 103.8),
                altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: speed,
                timestamp: base.addingTimeInterval(Double(second)))
        }
        var progress = SharedRideProgress()
        let jitter = [0.0, 2.5, -1.5, 3.0, -2.0, 4.0, -3.5]
        for second in 0..<600 {
            // Stationary fixes report zero or unavailable Doppler speed.
            progress.add(fix(jitter[second % jitter.count], second, speed: second.isMultiple(of: 2) ? 0 : -1))
        }
        require(progress.distanceMeters == 0 && progress.movingSeconds == 0,
                "a ten-minute stop adds no shared distance or moving time")
        for step in 1...60 {
            progress.add(fix(Double(step) * 6, 599 + step, speed: 6))
        }
        require(abs(progress.distanceMeters - fix(360, 0, speed: 0).distance(from: fix(0, 0, speed: 0))) < 1 &&
                abs(progress.movingSeconds - 60) < 0.001, "riding after a stop counts distance and only riding time")
        let ridden = progress.distanceMeters
        for step in 1...30 {
            progress.add(fix(360 + Double(step) * 2, 659 + step, speed: -1))
        }
        require(progress.distanceMeters - ridden > 60 - SharedRideProgress.minimumDisplacementMeters &&
                progress.movingSeconds > 60, "slow riding without Doppler speed still accumulates")
        let beforeGap = progress.distanceMeters
        progress.add(fix(1_000, 760, speed: 6))
        require(progress.distanceMeters == beforeGap, "a silent interval is never credited as ride distance")
    }

    static func friendMarkerMotion() throws {
        func point(_ longitude: Double) -> CLLocationCoordinate2D {
            .init(latitude: 1.3, longitude: longitude)
        }

        func fix(_ longitude: Double, captured: Double, received: Double, age: Double = 0) throws -> SocialRider {
            let state: [String: Any] = [
                "profile": ["id": "friend", "displayName": "Friend"],
                "latitude": 1.3, "longitude": longitude, "capturedAt": captured, "receivedAt": received,
                "horizontalAccuracy": 5.0, "sequence": Int(captured), "age": age
            ]
            return try JSONDecoder().decode(SocialRider.self, from: JSONSerialization.data(withJSONObject: state))
        }

        var marker = SocialRiderMapMotion(at: point(103.8))
        marker.move(to: point(103.8002), at: 20, duration: 2)
        require(abs(marker.position(at: 21).longitude - 103.8001) < 0.0000001,
                "the marker moves between reported locations")
        marker.move(to: point(103.8002), at: 21, duration: 2)
        require(marker.position(at: 22).longitude == 103.8002 && !marker.isMoving,
                "a repeated target cannot restart the animation")
        marker.move(to: point(103.8004), at: 22, duration: 2)
        let interrupted = marker.position(at: 23)
        marker.move(to: point(103.8006), at: 23, duration: 2)
        require(marker.position(at: 23).longitude == interrupted.longitude,
                "a fix that arrives during motion starts at the currently displayed position")
        require(marker.position(at: 50).longitude == 103.8006 && !marker.isMoving,
                "motion stops at the last fix without extrapolating")
        marker.move(to: point(103.8008), at: 50, duration: 0)
        require(marker.position(at: 50).longitude == 103.8008 && !marker.isMoving,
                "an unanimated update immediately shows the new fix")

        var crossing = SocialRiderMapMotion(at: point(179.9999))
        crossing.move(to: point(-179.9999), at: 100, duration: 2)
        require(abs(abs(crossing.position(at: 101).longitude) - 180) < 0.0000001,
                "a marker crosses the antimeridian by the short path")

        let now = Date()
        let previous = try fix(103.8, captured: 1000, received: 1001, age: 3)
        let normal = try fix(103.8002, captured: 1003, received: 1004)
        let delayed = try fix(103.8002, captured: 1009, received: 1010)
        let older = try fix(103.7998, captured: 999, received: 1000)
        let stale = try fix(103.8002, captured: 1003, received: 1004, age: 15)
        let jump = try fix(103.82, captured: 1003, received: 1004)
        require(SocialRiderMapMotion.duration(from: previous, to: normal, now: now) == 2.5,
                "ordinary fixes use a bounded glide between polls")
        for fix in [delayed, older, stale, jump] {
            require(SocialRiderMapMotion.duration(from: previous, to: fix, now: now) == 0,
                    "late, older, stale, and discontinuous fixes do not animate")
        }
    }

    static func main() async throws {
        require(SocialFailure.isCancellation(SocialFailure.cancelled), "provider cancellation should stay quiet")
        require(SocialFailure.isCancellation(CancellationError()), "task cancellation should stay quiet")
        require(SocialFailure.isCancellation(URLError(.cancelled)), "cancelled network requests should stay quiet")
        require(!SocialFailure.isCancellation(URLError(.timedOut)), "network timeouts should still be shown")
        let privacyFailures = try await FriendLiveServiceTests.privacyRegressions() + roomPrivacyRegressions()
        require(privacyFailures.isEmpty, privacyFailures.joined(separator: "\n"))
        try await linkAccountIsolation()
        try await FriendLiveServiceTests.run()
        profileSetupPresentation()
        sharedRideProgressIgnoresStationaryJitter()
        try friendMarkerMotion()
        try await automaticJoinSharing()
        try await SocialSavedRouteSharingTests.run()
        try await AccountRouteLibrarySyncTests.run()
        try await StravaDisconnectTests.run()
        try await profileMutationSerialization()
        try await photoSubscriberCancellationAndRetry()
        try await capabilitySnapshotReconciliation()
        let fixture=RideFixture();fixture.lostFirst=true
        let live=LiveRideService(client:fixture,uptime:{fixture.seconds},pollNanoseconds:10_000_000)
        live.prepareLocation={true}
        try await live.select(fixture.selected())
        live.updateLocation(CLLocation(coordinate:.init(latitude:1,longitude:2),altitude:0,horizontalAccuracy:5,verticalAccuracy:5,timestamp:Date()))
        try await live.startSharing(stats:false)
        try await wait { fixture.sequences.count>=2 }
        require(Array(fixture.sequences.prefix(2))==[0,1],"a lost accepted response never reuses its sequence")
        require(live.isSharing,"network loss does not revoke local sharing")
        fixture.seconds=14401
        try await wait { !live.isSharing }
        require(live.error?.contains("ended")==true,"bounded sharing expiry is explained")
        live.reset()

        let denied=RideFixture();denied.terminal=true
        let deniedLive=LiveRideService(client:denied,pollNanoseconds:10_000_000)
        deniedLive.prepareLocation={true};try await deniedLive.select(denied.selected())
        deniedLive.updateLocation(CLLocation(coordinate:.init(latitude:1,longitude:2),altitude:0,horizontalAccuracy:5,verticalAccuracy:5,timestamp:Date()))
        try await deniedLive.startSharing(stats:false)
        try await wait { !deniedLive.isSharing }
        require(denied.sequences.count==1,"terminal sharing rejection stops further publication")
        deniedLive.reset()

        for revoke in [false,true] {
            let network=RideFixture();network.dropSocket=true;network.revoked=revoke
            let service=LiveRideService(client:network)
            try await service.select(network.selected())
            try await wait { network.reads>=2 }
            if revoke {
                try await wait { service.ride==nil }
                require(service.riders.isEmpty,"confirmed membership revocation clears riders")
            } else {
                require(service.riders.count==1,"socket rotation retains fresh positions and portraits")
            }
            service.reset()
        }

        for delayedStart in [true,false] {
            let network=RideFixture()
            let service=LiveRideService(client:network)
            service.prepareLocation={true};try await service.select(network.selected())
            if !delayedStart { try await service.startSharing(stats:false) }
            network.holdStart=delayedStart;network.holdStop = !delayedStart
            let old=Task { () throws -> Void in
                if delayedStart { try await service.startSharing(stats:false) }
                else { await service.stopSharing() }
            }
            try await wait { network.held != nil }
            if delayedStart { await service.stopSharing() }
            else { try await service.startSharing(stats:false) }
            network.held?.resume();network.held=nil
            do { try await old.value } catch SocialFailure.cancelled { }
            require(service.isSharing == !delayedStart && network.serverSharing == !delayedStart,
                    "a delayed consent request cannot overtake the latest start/stop choice")
            // Snapshots read before any of those accepted changes cannot undo the latest choice,
            // even when another replica's clock stamps them later.
            try await wait { !network.sockets.isEmpty }
            let socket=network.sockets.last!
            for retired in 0..<network.leaseEpoch {
                socket.queue.append(network.snapshot(epoch:retired,sharing:delayedStart,serverTime:9_999_999))
            }
            try await wait { socket.delivered>=network.leaseEpoch }
            require(service.isSharing == !delayedStart && service.ride?.epoch == "consent-\(network.leaseEpoch)",
                    "reordered start/stop leaves only the latest consent generation in effect")
            service.reset()
        }

        // Consent generation, not server time, orders live snapshots against this phone's choices.
        let ordered=RideFixture()
        let orderedLive=LiveRideService(client:ordered,pollNanoseconds:10_000_000)
        orderedLive.prepareLocation={true}
        try await orderedLive.select(ordered.selected())
        try await wait { !ordered.sockets.isEmpty }
        let stream=ordered.sockets.last!
        try await orderedLive.startSharing(stats:false)
        require(orderedLive.isSharing && ordered.leaseEpoch==1,"sharing was accepted")
        // Read before the accepted consent, but stamped later by a replica with a fast clock.
        stream.queue.append(ordered.snapshot(epoch:0,sharing:false,serverTime:9_999_999))
        try await wait { stream.delivered>=1 }
        require(orderedLive.isSharing && ordered.serverSharing,"a stale sharing:false snapshot cannot cancel accepted sharing")
        // A current-generation snapshot from a replica with a slow clock still applies.
        stream.queue.append(ordered.snapshot(epoch:1,sharing:true,serverTime:1))
        try await wait { stream.delivered>=2 }
        require(orderedLive.isSharing && orderedLive.ride?.serverTime==1,"current consent snapshots apply regardless of server clock")
        // The server ending this same consent (expiry keeps the epoch) is honored.
        ordered.serverSharing=false
        stream.queue.append(ordered.snapshot(epoch:1,sharing:false,serverTime:1))
        try await wait { !orderedLive.isSharing }
        require(orderedLive.ride?.sharing==false,"a matching current revocation stops local sharing")
        orderedLive.reset()

        // A viewer's reconnect notice clears on the next healthy snapshot.
        let viewer=RideFixture();viewer.socketDrops=1
        let watching=LiveRideService(client:viewer,pollNanoseconds:10_000_000,reconnectNanoseconds:10_000_000)
        var notices:[LiveRideService.Notice?]=[]
        let noticeObserver=watching.$error.sink { _ in notices.append(watching.notice) }
        try await watching.select(viewer.selected())
        try await wait { viewer.sockets.count>=2 }
        viewer.sockets.last!.queue.append(viewer.snapshot)
        try await wait { notices.contains(.reconnecting) && watching.error==nil }
        require(!watching.isSharing && watching.notice==nil,"a healthy snapshot clears a viewer's reconnect notice")
        noticeObserver.cancel()
        watching.reset()

        // Publishing and sharing-ended notices persist until resolved, but never into the next ride.
        let rider=RideFixture();rider.stateFailures=1_000
        let sharing=LiveRideService(client:rider,pollNanoseconds:10_000_000,reconnectNanoseconds:10_000_000)
        sharing.prepareLocation={true}
        try await sharing.select(rider.selected())
        sharing.updateLocation(CLLocation(coordinate:.init(latitude:1,longitude:2),altitude:0,horizontalAccuracy:5,verticalAccuracy:5,timestamp:Date()))
        try await sharing.startSharing(stats:false)
        try await wait { sharing.notice == .publishFailed && !rider.sockets.isEmpty }
        rider.sockets.last!.queue.append(rider.snapshot)
        try await wait { rider.sockets.last!.delivered>=1 }
        require(sharing.notice == .publishFailed,"a healthy snapshot does not hide a publishing failure")
        rider.stateFailures=0
        try await wait { sharing.notice==nil }
        rider.terminal=true
        // The publisher sends only newer fixes; a fresh fix reaches the terminal response.
        sharing.updateLocation(CLLocation(coordinate:.init(latitude:1,longitude:2.001),altitude:0,horizontalAccuracy:5,verticalAccuracy:5,timestamp:Date().addingTimeInterval(1)))
        try await wait { sharing.notice == .sharingEnded }
        rider.sockets.last!.queue.append(rider.snapshot)
        try await wait { rider.sockets.last!.delivered>=2 }
        require(sharing.notice == .sharingEnded && !sharing.isSharing,"sharing-ended persists until the rider acts")
        try await sharing.select(rider.selected())
        require(sharing.notice==nil && sharing.error==nil,"notices never carry into the next ride")
        sharing.reset()

        let auth=AuthFixture();let config=URLSessionConfiguration.ephemeral
        config.protocolClasses=[ProtocolFixture.self]
        let urlSession=URLSession(configuration:config)
        let client=BicinoSocialClient(session:auth,baseURL:URL(string:"https://social.example.test/v1/social"),urlSession:urlSession)
        _ = try await client.json("group-rides/preview",method:"POST",body:["code":"secret-is-in-the-body"])
        require(auth.refreshes==[false,true],"401 causes one forced token refresh")
        auth.switchDuringToken = true
        do {
            _ = try await client.json("library/routes", method: "POST", body: ["title":"private"])
            preconditionFailure("must stop before sending a stale account request")
        } catch SocialFailure.accountChanged {}
        auth.switchDuringToken = false
        let requests=ProtocolFixture.state.requests
        require(requests.count==2 && requests[0].value(forHTTPHeaderField:"Idempotency-Key")==requests[1].value(forHTTPHeaderField:"Idempotency-Key"),"authentication retries preserve their operation key")
        require(requests[0].url!.path=="/v1/social/group-rides/preview","capability code is absent from request URL")
        require(requests[1].value(forHTTPHeaderField:"Authorization")=="Bearer fresh","retry uses the refreshed token")
        ProtocolFixture.state.reset(failing:true)
        _ = try await client.json("group-rides",method:"POST",body:["routeID":"owned-route"])
        let retried=ProtocolFixture.state.requests
        require(retried.count==2 && retried[0].value(forHTTPHeaderField:"Idempotency-Key")==retried[1].value(forHTTPHeaderField:"Idempotency-Key"),"lost mutation responses retry the same operation instead of creating another room")
        ProtocolFixture.state.reset(failing:true)
        do {
            _ = try await client.json("group-rides/ride-1/state",method:"POST",body:["sequence":1])
            preconditionFailure("state transport failure must reach its publisher")
        } catch is URLError { }
        require(ProtocolFixture.state.requests.count==1,"state retransmission belongs to the monotonic publisher")
        // A lost deletion response retries with its operation key; the account's own
        // authenticated answer that deletion is under way completes it.
        let orchestrator=SocialAccountDeletion(store:SocialTestStore(),client:client,anonymous:client)
        for code in ["account_deleting","account_deleted"] {
            ProtocolFixture.state.reset(failing:true,responseCode:code)
            let completed=try await orchestrator.delete(profileID:"owner",accountUID:"uid-owner",reauthenticate:{ nil })
            require(completed.profileID=="owner" && orchestrator.pending==nil,"accepted deletion completes after a lost response")
            require(ProtocolFixture.state.requests.count==2,"the transport retry reuses the deletion operation")
        }
        // A provider identity that disappeared is not proof: only the receipt can confirm it.
        auth.failure = .identityMissing
        ProtocolFixture.state.reset(failing:false)
        do {
            _ = try await orchestrator.delete(profileID:"owner",accountUID:"uid-owner",reauthenticate:{ nil })
            preconditionFailure("a missing identity must not be treated as completed deletion")
        } catch SocialFailure.identityMissing { }
        let resolve=ProtocolFixture.state.requests.last!
        require(resolve.url!.path=="/v1/social/deletion-receipts/resolve" && resolve.value(forHTTPHeaderField:"Authorization")==nil,
                "receipt confirmation is anonymous and keeps its secret out of the URL")
        require(orchestrator.pending != nil,"an unconfirmed receipt is retained for recovery")
        auth.failure = nil
        ProtocolFixture.state.reset(failing:false,responseCode:"account_unavailable")
        do {
            _ = try await orchestrator.delete(profileID:"owner",accountUID:"uid-owner",reauthenticate:{ nil })
            preconditionFailure("unconfirmed deletion must not be treated as complete")
        } catch SocialFailure.server("account_unavailable") { }
        // PRIV-012: GET retries use the successful attempt's start time; transport-retried
        // mutations keep the first attempt's start time so idempotent replays stay bounded.
        ProtocolFixture.state.reset(failing: true, firstDelay: 0.15)
        let timedGet = try await client.timedRequest("group-rides/ride-1", method: "GET")
        require(ProtocolFixture.state.requests.count == 2, "timed-out GET retried once")
        require(timedGet.startedAt >= ProtocolFixture.state.firstAttemptEnded()!,
                "retried GET uses the retry attempt clock instead of the timed-out attempt")
        ProtocolFixture.state.reset(failing: false, firstDelay: 0.15)
        let refreshedGet = try await client.timedRequest("group-rides/ride-1", method: "GET")
        require(ProtocolFixture.state.requests.count == 2, "401 GET retried after token refresh")
        require(refreshedGet.startedAt >= ProtocolFixture.state.firstAttemptEnded()!,
                "401-retried GET uses the post-refresh attempt clock")
        ProtocolFixture.state.reset(failing: true, firstDelay: 0.15)
        let timedPost = try await client.timedRequest("group-rides/ride-1/consent", method: "POST", body: Data("{}".utf8))
        require(ProtocolFixture.state.requests.count == 2, "timed-out mutation retried once")
        require(timedPost.startedAt < ProtocolFixture.state.firstAttemptEnded()!,
                "transport-retried mutation keeps its first attempt clock for idempotent replay safety")
        urlSession.invalidateAndCancel()

        let secret="capability-secret-1234567890"
        for scheme in ["https://bicino.com/social","bikecomputer://social","bikecomputer-dev://social"] {
            require(SocialLinkTarget(url:URL(string:scheme+"/ride#"+secret)!)?.id==secret,"native and web fragments route identically")
            require(SocialLinkTarget(url:URL(string:scheme+"/ride/"+secret)!)==nil,"secrets in request paths are rejected")
        }
        let bounds=CGRect(x:0,y:0,width:466,height:466)
        for angle in stride(from:0.0,to:360.0,by:45) {
            let dx=sin(angle * .pi/180),dy = -cos(angle * .pi/180)
            let projected=CGPoint(x:233+1000*dx,y:233+1000*dy)
            let edge=SocialMapGeometry.edgeCenter(projected:projected,bounds:bounds)!
            require((edge.x-233)*dx>=0 && (edge.y-233)*dy>=0,"edge follows the projected point after panning or rotation")
        }
        require(abs(SocialMapGeometry.edgeCenter(projected:CGPoint(x:-100,y:100),bounds:bounds)!.x-42)<0.00001,"a panned rider stays on the projected side of the map")
        let phone = CGRect(x: 0, y: 0, width: 320, height: 568)
        let normal = SocialMapMarkerStyle()
        require(normal.pictureDiameter == 40 && normal.numberHeight == 20 && normal.distanceWidth == 96 &&
                normal.clusterWidth == 27 && normal.initialsFontSize == 15 && normal.numberFontSize == 12 &&
                normal.badgeSize == CGSize(width: 96, height: 62), "normal (1×) keeps the shipped marker appearance")
        var previous = normal
        for scale in FriendMarkerScale.allCases {
            let style = SocialMapMarkerStyle(scale: scale)
            let factor = style.pictureDiameter / normal.pictureDiameter
            require(abs(factor - CGFloat(scale.factor)) < 0.0001 &&
                    abs(style.numberFontSize / normal.numberFontSize - factor) < 0.0001 &&
                    abs(style.initialsFontSize / normal.initialsFontSize - factor) < 0.0001 &&
                    abs(style.numberHeight / normal.numberHeight - factor) < 0.0001,
                    "portraits, initials and numbers scale together")
            require(style.pictureDiameter >= previous.pictureDiameter && style.badgeSize.width >= previous.badgeSize.width &&
                    style.badgeSize.height >= previous.badgeSize.height, "a larger choice never shrinks a marker")
            for point in [CGPoint(x: -1000, y: -1000), CGPoint(x: 2000, y: 100), CGPoint(x: 100, y: 2000)] {
                let center = SocialMapGeometry.edgeCenter(projected: point, bounds: phone, badgeSize: style.badgeSize)!
                let rect = CGRect(x: center.x-style.badgeSize.width/2, y: center.y-style.badgeSize.height/2,
                                  width: style.badgeSize.width, height: style.badgeSize.height)
                require(phone.contains(rect), "every size up to 3× fits at the map edge on a small phone")
            }
            require(style.annotationSize.width <= style.pictureDiameter + 4 && style.annotationSize.height <= style.pictureDiameter + 4,
                    "on-map hit areas cover only the visible portrait")
            let anchor = style.annotationSize.height / 2 - style.annotationCenterOffset.y
            require(abs(anchor - (style.pictureDiameter + 2)) < 0.0001, "the rider coordinate stays at the portrait's bottom centre")
            require(style.showsOnMap(CGPoint(x: style.pictureDiameter / 2 + 12, y: 300), in: phone),
                    "a fully visible rider near the side stays on the map")
            require(!style.showsOnMap(CGPoint(x: 10, y: 300), in: phone), "a clipped portrait becomes an edge badge")
            previous = style
        }
        let triple = SocialMapMarkerStyle(scale: .triple)
        require(triple.pictureDiameter == 120 && triple.numberFontSize == 36, "the largest choice is three times the normal marker")
        require(SocialMapGeometry.edgeCenter(projected: CGPoint(x: -100, y: -100), bounds: CGRect(x: 0, y: 0, width: 50, height: 50),
                                            badgeSize: triple.badgeSize) == nil, "tiny map areas never place oversized edge markers")
        friendMarkerScaleMigration()
        try await SocialMaintenanceTests.run()
        print("Social publisher, expiry, reconnect/revocation, notices, HTTP retry, deletion, link and projected-edge regressions passed")
    }

    private static func linkAccountIsolation() async throws {
        let network = LinkFixture()
        let loader = SocialLinkLoader(client: network, currentGeneration: { network.generation })
        for kind in ["shared", "ride"] {
            let url = URL(string: "https://bicino.com/social/\(kind)#capability-secret-1234567890")!
            try await loader.load(url)
            require(loader.value(for: url) != nil, "authorized link data is available")
            network.generation = UUID()
            require(loader.value(for: url) == nil, "ASP-004: changing accounts hides an already loaded preview synchronously")
            network.failure = .server("not_found")
            do { try await loader.load(url); preconditionFailure("new account must be denied") }
            catch SocialFailure.server("not_found") { }
            require(loader.value(for: url) == nil, "a denied replacement read cannot fall back to another account's preview")
            network.failure = nil; network.hold = true
            let previous = Task { try await loader.load(url) }
            try await wait { network.held != nil }
            network.generation = UUID(); loader.reset()
            network.held?.resume(); network.held = nil
            do { try await previous.value; preconditionFailure("retired preview must be discarded") }
            catch SocialFailure.cancelled { }
            require(loader.value(for: url) == nil, "ASP-004: a pending response cannot repopulate a new account")
        }
        let oldURL = URL(string: "https://bicino.com/social/ride#old-capability-secret-1234567890")!
        let newURL = URL(string: "https://bicino.com/social/ride#new-capability-secret-1234567890")!
        network.hold = true
        let previous = Task { try await loader.load(oldURL) }
        try await wait { network.held != nil }
        try await loader.load(newURL)
        network.held?.resume(); network.held = nil
        do { try await previous.value; preconditionFailure("old link response must be discarded") }
        catch SocialFailure.cancelled { }
        require(loader.value(for: oldURL) == nil && loader.value(for: newURL) != nil,
                "an old link response cannot replace the current link even within one account")
    }

    private static func roomPrivacyRegressions() async throws -> [String] {
        var failures: [String] = []
        let messages = RideFixture()
        let messageService = LiveRideService(client: messages)
        try await messageService.select(messages.selected())
        messages.holdMessages = true
        let oldMessages = Task { try await messageService.refreshMessages() }
        try await wait { messages.heldMessages != nil }
        messageService.reset()
        messages.heldMessages?.resume(); messages.heldMessages = nil
        do { try await oldMessages.value } catch SocialFailure.cancelled { }
        if !messageService.messages.isEmpty { failures.append("ASP-003: a retired room restored its private messages after reset") }
        messageService.reset()

        let reconnect = RideFixture()
        let reconnectService = LiveRideService(client: reconnect)
        try await reconnectService.select(reconnect.selected())
        try await wait { !reconnect.sockets.isEmpty }
        reconnect.holdRead = true
        reconnect.readFailure = .server("membership_required")
        // Invalid socket input drives the real reconnect membership check.
        reconnect.sockets[0].queue.append(.string("{}"))
        try await wait { reconnect.heldRead != nil }
        reconnectService.reset()
        reconnect.readFailure = nil; reconnect.roomID = "ride-2"
        try await reconnectService.select(reconnect.selected())
        reconnect.heldRead?.resume(); reconnect.heldRead = nil
        for _ in 0..<30 { await Task.yield() }
        if reconnectService.ride?.id != "ride-2" { failures.append("ASP-003: an old reconnect rejection cleared the newly selected room") }
        reconnectService.reset()

        let leaving = RideFixture()
        let leavingService = LiveRideService(client: leaving)
        try await leavingService.select(leaving.selected())
        leaving.holdStop = true
        let oldLeave = Task { try await leavingService.leave() }
        try await wait { leaving.held != nil }
        leavingService.reset(); leaving.roomID = "ride-2"
        try await leavingService.select(leaving.selected())
        leaving.held?.resume(); leaving.held = nil
        do { try await oldLeave.value } catch SocialFailure.cancelled { }
        if leavingService.ride?.id != "ride-2" || leaving.mutations.contains("group-rides/ride-1/leave") {
            failures.append("ASP-003: a delayed Leave crossed the room/session boundary")
        }
        leavingService.reset()

        for failure in [SocialFailure.server("authentication_required"), .server("account_deleted"), .identityMissing] {
            let network = RideFixture()
            let service = LiveRideService(client: network)
            try await service.select(network.selected())
            try await wait { !network.sockets.isEmpty }
            network.readFailure = failure
            network.sockets[0].queue.append(.string("{}"))
            try await wait { network.reads >= 2 }
            for _ in 0..<30 { await Task.yield() }
            if service.ride != nil { failures.append("ASP-005: group snapshot survived confirmed identity loss: \(failure)") }
            service.reset()
        }

        // PRIV-012: a slow initial GET does not permanently inflate rider ages after reconnect.
        let slowStart = RideFixture()
        slowStart.serverTime = 1030.0
        slowStart.customRiders = [["profile": ["id": "friend", "displayName": "Friend"],
            "latitude": 1.0, "longitude": 2.0, "capturedAt": 1030.0, "receivedAt": 1030.0,
            "horizontalAccuracy": 5.0, "sequence": 1, "age": 0.0]]
        slowStart.readStartOffsets = [.seconds(-30), .zero]
        let slowService = LiveRideService(client: slowStart, pollNanoseconds: 10_000_000, reconnectNanoseconds: 10_000_000)
        try await slowService.select(slowStart.selected())
        try await wait { !slowStart.sockets.isEmpty }
        slowStart.sockets[0].queue.append(slowStart.snapshot)
        try await wait { slowStart.sockets[0].delivered >= 1 && !slowService.riders.isEmpty }
        if slowService.riders.count != 1 || slowService.riders[0].age(at: Date()) < SocialRiderMapMotion.freshAge {
            failures.append("PRIV-012: initial slow-GET upper bound did not conservatively age first frame")
        }
        // Trigger reconnect GET, which returns a tight clock and refreshes snapshotClock.
        slowStart.sockets[0].queue.append(.string("{}"))
        try await wait { slowStart.sockets.count >= 2 }
        slowStart.sockets[1].queue.append(slowStart.snapshot)
        try await wait { slowStart.sockets[1].delivered >= 1 && slowService.notice == nil }
        if slowService.riders.count != 1 || slowService.riders[0].age(at: Date()) >= SocialRiderMapMotion.freshAge {
            failures.append("PRIV-012: reconnect GET did not refresh inflated snapshotClock for fresh live riders")
        }
        slowService.reset()

        // PRIV-011: waiting for stopSharing() when switching rides does not double-count initial rider age.
        let switching = RideFixture()
        switching.serverTime = 1030.0
        let switchService = LiveRideService(client: switching, pollNanoseconds: 10_000_000, reconnectNanoseconds: 10_000_000)
        try await switchService.select(switching.selected())
        switching.roomID = "ride-2"
        switching.customRiders = [["profile": ["id": "friend", "displayName": "Friend"],
            "latitude": 1.0, "longitude": 2.0, "capturedAt": 1000.0, "receivedAt": 1000.0,
            "horizontalAccuracy": 5.0, "sequence": 1, "age": 30.0]]
        switching.holdStop = true
        let nextRide = try switching.selected()
        let selectTask = Task { try await switchService.select(nextRide) }
        try await wait { switching.held != nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        switching.held?.resume(); switching.held = nil
        try await selectTask.value
        if let initialRider = switchService.ride?.riders.first {
            if abs(initialRider.age(at: Date()) - initialRider.ageSeconds) > 0.1 {
                failures.append("PRIV-011: stopSharing() wait was double-counted on initial rider snapshot")
            }
        } else {
            failures.append("PRIV-011: initial rider missing after ride switch")
        }
        switchService.reset()

        return failures
    }

    /// PR 610 stored separate picture and number sizes; the combined size
    /// replaces them exactly once and never re-reads them.
    private static func friendMarkerScaleMigration() {
        var suites: [String] = []
        func defaults(_ values: [String: Any]) -> UserDefaults {
            let suite = "bicino.friend-marker-scale.\(UUID().uuidString)"
            suites.append(suite)
            let defaults = UserDefaults(suiteName: suite)!
            for (key, value) in values { defaults.set(value, forKey: key) }
            return defaults
        }
        let picture = FriendMarkerScale.legacyPictureKey, number = FriendMarkerScale.legacyNumberKey
        require(FriendMarkerScale.load(from: defaults([:])) == .normal, "a new install starts at the normal size")
        let medium = defaults([picture: "medium", number: "medium"])
        require(FriendMarkerScale.load(from: medium) == .normal, "the previous default keeps the normal appearance")
        require(medium.object(forKey: picture) == nil && medium.object(forKey: number) == nil,
                "the separate PR 610 sizes are retired after migration")
        let enlarged = defaults([picture: "large", number: "small"])
        require(FriendMarkerScale.load(from: enlarged) == .oneAndQuarter, "an enlarged marker stays enlarged at the nearest size")
        require(enlarged.integer(forKey: FriendMarkerScale.defaultsKey) == 125, "the migrated size is stored once")
        require(FriendMarkerScale.load(from: defaults([number: "large"])) == .oneAndQuarter, "enlarged numbers alone also stay enlarged")
        require(FriendMarkerScale.load(from: defaults([picture: "small", number: "small"])) == .normal,
                "sizes below normal are no longer offered")
        require(FriendMarkerScale.load(from: defaults([FriendMarkerScale.defaultsKey: 300, picture: "small"])) == .triple,
                "a stored combined size is never migrated again")
        require(FriendMarkerScale.resolved(0) == .normal && FriendMarkerScale.resolved(999) == .triple &&
                FriendMarkerScale.resolved(180) == .double, "unknown stored or received values use the nearest offered size")
        require(FriendMarkerScale.allCases.first == .normal && FriendMarkerScale.allCases.last?.factor == 3,
                "choices run from normal to three times normal")
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    private static func profileMutationSerialization() async throws {
        let queue = SocialProfileMutationQueue()
        let fixture = ProfileEditFixture()
        let generation = fixture.generation
        let name = Task { @MainActor in
            try await queue.perform(generation: generation, currentGeneration: { fixture.generation }) {
                fixture.seenVersions.append(fixture.version)
                await withCheckedContinuation { fixture.held = $0 }
                fixture.name = "New name"
                fixture.version += 1
            }
        }
        try await wait { fixture.held != nil }
        let privacy = Task { @MainActor in
            try await queue.perform(generation: generation, currentGeneration: { fixture.generation }) {
                fixture.seenVersions.append(fixture.version)
                fixture.notifications = false
                fixture.version += 1
            }
        }
        await Task.yield()
        require(fixture.seenVersions == [1], "a preference edit waits for the preceding profile field response")
        fixture.held?.resume(); fixture.held = nil
        try await name.value
        try await privacy.value
        require(fixture.seenVersions == [1, 2] && fixture.name == "New name" && !fixture.notifications,
            "successive autosaves use the latest version and preserve each other's settings")

        do {
            try await queue.perform(generation: generation, currentGeneration: { fixture.generation }) {
                throw SocialFailure.unavailable
            }
            preconditionFailure("a failed save must be reported")
        } catch SocialFailure.unavailable { }
        try await queue.perform(generation: generation, currentGeneration: { fixture.generation }) {
            fixture.version += 1
        }
        require(fixture.version == 4, "a failed save does not block later changes")

        let held = Task { @MainActor in
            try await queue.perform(generation: generation, currentGeneration: { fixture.generation }) {
                await withCheckedContinuation { fixture.held = $0 }
            }
        }
        try await wait { fixture.held != nil }
        let retired = Task { @MainActor in
            try await queue.perform(generation: generation, currentGeneration: { fixture.generation }) {
                fixture.retiredEditRan = true
            }
        }
        await Task.yield()
        fixture.generation = UUID()
        fixture.held?.resume(); fixture.held = nil
        do { try await held.value; preconditionFailure("an old account's response must be rejected") }
        catch SocialFailure.accountChanged { }
        do { try await retired.value; preconditionFailure("a queued edit must not cross an account change") }
        catch SocialFailure.accountChanged { }
        require(!fixture.retiredEditRan, "an old account's pending settings never run against a new account")
    }

    private static func profileSetupPresentation() {
        require(SocialUsername.normalized("  @Chris_1 \n") == "chris_1",
            "rider lookup accepts a pasted handle with an at-sign, case and whitespace")
        require(SocialUsername.normalized("Chris_1") == "chris_1",
            "rider lookup also accepts a username without an at-sign")
        require(SocialUsername.normalized("@@chris") == "@chris",
            "lookup does not silently repair malformed handles")
        let suite = "SocialProfileSetupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = SocialProfileSetupHistory(defaults: defaults)
        let empty = SocialProfile(id: "first", username: nil, displayName: "Rider",
            avatarID: nil, version: 1, privacy: nil)
        require(history.shouldOffer(for: empty), "a new profile is offered setup")
        history.recordOffer(for: empty)
        let relaunched = SocialProfileSetupHistory(defaults: UserDefaults(suiteName: suite)!)
        require(!relaunched.shouldOffer(for: empty), "skipping setup survives a relaunch and later sign-in")
        require(empty.needsProfileSetup, "skipping keeps the completion reminder available")
        let other = SocialProfile(id: "second", username: nil, displayName: "Rider",
            avatarID: nil, version: 1, privacy: nil)
        require(relaunched.shouldOffer(for: other), "one account's skip does not suppress another account's setup")
        let complete = SocialProfile(id: "complete", username: "chris", displayName: "Chris",
            avatarID: nil, version: 2, privacy: nil)
        require(!history.shouldOffer(for: complete), "a completed profile without an optional photo needs no prompt")
        var draft = SocialProfileDraft(profile: empty)
        require(draft.name.isEmpty && !draft.isValid, "new users choose their public name rather than accepting a placeholder")
        draft.name = "  Chris  "
        draft.username = "  CHRIS_1  "
        require(draft.isValid && draft.normalizedName == "Chris" && draft.normalizedUsername == "chris_1",
            "saved names are trimmed and usernames normalized")
        for username in ["ab", "1rider", "has space", String(repeating: "a", count: 31)] {
            draft.username = username
            require(!draft.isValid, "invalid usernames cannot be submitted")
        }
        draft.username = "chris"
        draft.name = "   "
        require(!draft.isValid, "a blank public name cannot be submitted")

    }

    private static func photoSubscriberCancellationAndRetry() async throws {
        @MainActor
        final class PhotoFetchFixture {
            struct Transfer {
                let id: UUID
                let asset: String
                var cancelled = false
                let continuation: CheckedContinuation<Data, Error>
            }
            var generation = UUID()
            var media = true
            var protected: Set<String> = []
            var startedCount = 0
            var activeCount = 0
            var maxActive = 0
            var transfers: [Transfer] = []
            var failAssets: Set<String> = []
            var immediateResponses: [String: String] = [:]
            var completed: Set<String> = []

            func fetch(_ asset: String) async throws -> Data {
                startedCount += 1
                activeCount += 1
                maxActive = max(maxActive, activeCount)
                defer { activeCount -= 1 }
                if failAssets.contains(asset) { throw SocialFailure.unavailable }
                if let value = immediateResponses[asset] { return Data(value.utf8) }
                let id = UUID()
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        transfers.append(Transfer(id: id, asset: asset, cancelled: Task.isCancelled, continuation: continuation))
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in
                        guard let self, let index = self.transfers.firstIndex(where: { $0.id == id }) else { return }
                        self.transfers[index].cancelled = true
                    }
                }
            }

            func finishFirst(asset: String, value: String) {
                let index = transfers.firstIndex { $0.asset == asset }!
                let transfer = transfers.remove(at: index)
                transfer.continuation.resume(returning: Data(value.utf8))
            }
        }

        let fixture = PhotoFetchFixture()
        let store = SocialPhotoStore<String>(
            maxCacheCount: 2,
            maxInFlightLoads: 6,
            currentGeneration: { fixture.generation },
            isMediaEnabled: { fixture.media },
            protectedAvatarIDs: { fixture.protected },
            fetch: { try await fixture.fetch($0) },
            decode: { String(decoding: $0, as: UTF8.self) }
        )

        func profile(_ id: String, avatar: String) -> SocialProfile {
            SocialProfile(id: id, username: id, displayName: id, avatarID: avatar, version: 1, privacy: nil)
        }

        // PS-005: Shared lookup deduplicates; cancelling one subscriber completes promptly
        // without cancelling the shared transfer; cancelling the last subscriber cancels
        // the underlying transfer while holding its slot until it exits, and stale completion
        // cannot overwrite or remove a replacement request.
        let p1 = profile("p1", avatar: "a1")
        let sub1 = Task {
            await store.loadPhotos([p1])
            fixture.completed.insert("first subscriber")
        }
        let sub2 = Task {
            await store.loadPhotos([p1])
            fixture.completed.insert("second subscriber")
        }
        try await wait { fixture.transfers.count == 1 && store.subscriberCount(for: "a1") == 2 }
        require(fixture.startedCount == 1 && store.activeSlots == 1, "shared photo lookup deduplicates transfers")

        sub1.cancel()
        try await wait { fixture.completed.contains("first subscriber") }
        require(!fixture.transfers[0].cancelled && store.activeSlots == 1 && store.subscriberCount(for: "a1") == 1,
                "cancelling one subscriber completes promptly while keeping the shared transfer alive")

        sub2.cancel()
        try await wait { fixture.completed.contains("second subscriber") && fixture.transfers[0].cancelled }
        require(store.activeSlots == 1, "slot stays held until the cancelled transfer actually exits")

        let replacement = Task { await store.loadPhotos([p1]) }
        try await wait { fixture.transfers.count == 2 }
        fixture.finishFirst(asset: "a1", value: "stale")
        try await wait { store.activeSlots == 1 }
        require(store.photos["a1"] == nil && fixture.transfers.count == 1 && store.subscriberCount(for: "a1") == 1,
                "stale transfer completion cannot write a photo or remove its replacement")
        fixture.finishFirst(asset: "a1", value: "fresh")
        await replacement.value
        require(store.photos["a1"] == "fresh" && store.activeSlots == 0,
                "replacement transfer writes its photo and releases its slot")

        // PS-005: Structured refresh failure cancels its child photo wait promptly while
        // preserving an independent rider portrait preload.
        let rider = profile("rider", avatar: "rider-avatar")
        let friend = profile("f1", avatar: "friend-avatar")
        let preloadEpoch = store.epoch
        let riderPreload = Task { @MainActor in
            await store.loadPhoto("rider-avatar", generation: fixture.generation, epoch: preloadEpoch)
        }
        try await wait { fixture.transfers.contains { $0.asset == "rider-avatar" } }
        func failAuxiliaryRead() async throws {
            try await wait { fixture.transfers.contains { $0.asset == "friend-avatar" } }
            throw SocialFailure.unavailable
        }
        let refresh = Task {
            do {
                async let header: Void = store.loadPhotos([rider, friend])
                try await failAuxiliaryRead()
                await header
                preconditionFailure("Expected the auxiliary read to fail")
            } catch SocialFailure.unavailable {
                fixture.completed.insert("failed refresh")
            } catch {
                preconditionFailure("Unexpected refresh error: \(error)")
            }
        }
        try await wait { fixture.completed.contains("failed refresh") }
        await refresh.value
        try await wait { fixture.transfers.first(where: { $0.asset == "friend-avatar" })?.cancelled == true }
        require(fixture.transfers.first(where: { $0.asset == "rider-avatar" })?.cancelled == false,
                "failed structured refresh cancels undemanded portraits promptly while keeping rider preload alive")
        fixture.finishFirst(asset: "friend-avatar", value: "ignored")
        fixture.finishFirst(asset: "rider-avatar", value: "rider-img")
        await riderPreload.value
        try await wait { store.activeSlots == 0 }
        require(store.photos["rider-avatar"] == "rider-img" && store.photos["friend-avatar"] == nil,
                "independent rider preload completes after structured refresh fails")

        // PS-005: Media/account invalidation drains waiting subscribers promptly and preserves
        // the six-slot cap across epochs.
        store.clear()
        fixture.maxActive = 0
        for idx in 1...7 {
            let p = profile("e1-\(idx)", avatar: "e1-\(idx)")
            Task {
                await store.loadPhotos([p])
                fixture.completed.insert(p.id)
            }
        }
        try await wait {
            fixture.transfers.count == 6 && store.activeSlots == 6
                && (1...7).allSatisfy { store.subscriberCount(for: "e1-\($0)") == 1 }
        }
        let oldAssets = fixture.transfers.map(\.asset)
        store.clear()
        try await wait { (1...7).allSatisfy { fixture.completed.contains("e1-\($0)") } }
        let epoch2Task = Task { await store.loadPhotos([profile("e2", avatar: "e2")]) }
        try await wait { store.subscriberCount(for: "e2") == 1 }
        require(fixture.transfers.count == 6 && fixture.maxActive == 6,
                "new-epoch transfer waits until an old-epoch transfer exits so max 6 active downloads holds across epochs")
        for asset in oldAssets {
            fixture.finishFirst(asset: asset, value: "old")
        }
        try await wait { fixture.transfers.contains { $0.asset == "e2" } }
        fixture.finishFirst(asset: "e2", value: "new-e2")
        await epoch2Task.value
        try await wait { store.activeSlots == 0 }
        require(store.photos["e2"] == "new-e2" && store.photos.count == 1 && fixture.maxActive == 6,
                "invalidation drains subscribers, blocks stale epoch writes, and enforces max 6 slots across epochs")

        // PS-006: Task ID tracks media, avatar, cached/missing state, and explicit refresh revision
        // without retry loops on nil failures, and retries on explicit refresh or eviction.
        store.clear()
        fixture.protected = ["header-1"]
        fixture.failAssets = ["f6"]
        fixture.immediateResponses = ["header-1": "h1", "f7": "img7"]
        let headerProfile = profile("h1", avatar: "header-1")
        let friend6 = profile("f6", avatar: "f6")
        let friend7 = profile("f7", avatar: "f7")
        var revision = 0
        func taskID(for p: SocialProfile) -> SocialPhotoTaskID? {
            let cached = p.avatarID.map { store.photos[$0] != nil } ?? false
            return SocialPhotoTaskID.make(for: p, media: fixture.media, hasCachedPhoto: cached, refreshRevision: revision)
        }

        let initialID = taskID(for: friend6)
        require(initialID != nil, "missing visible portrait has an active task identity")
        await store.loadPhotos([friend6])
        require(store.photos["f6"] == nil && taskID(for: friend6) == initialID,
                "PS-006: a failed portrait load does not change task identity or cause a retry loop")

        fixture.failAssets.remove("f6")
        fixture.immediateResponses["f6"] = "img6"
        revision += 1
        let refreshID = taskID(for: friend6)
        require(refreshID != nil && refreshID != initialID,
                "PS-006: explicit refresh revision changes task identity for missing portraits")
        await store.loadPhotos([headerProfile, friend6])
        require(store.photos["f6"] == "img6" && taskID(for: friend6) == nil,
                "PS-006: cached portrait clears task identity")
        revision += 1
        require(taskID(for: friend6) == nil,
                "PS-006: explicit refresh keeps cached portraits cached without reloading")

        // Evict friend6 (maxCacheCount == 2, header-1 protected) by loading friend7.
        await store.loadPhotos([friend7])
        require(store.photos["header-1"] == "h1" && store.photos["f6"] == nil && store.photos["f7"] == "img7",
                "eviction protects header avatars and evicts oldest non-header avatar")
        let evictedID = taskID(for: friend6)
        require(evictedID != nil, "PS-006: evicting a mounted portrait transitions task identity to retry")
        await store.loadPhotos([friend6])
        require(store.photos["f6"] == "img6" && store.photos["f7"] == nil && taskID(for: friend6) == nil,
                "PS-006: reloaded portrait returns to cached state")
    }

    private static func capabilitySnapshotReconciliation() async throws {
        @MainActor
        final class FriendNetworkFixture: SocialRideNetworking {
            var pollCount = 0
            var deleteCount = 0
            func request(_ path: String, method: String, body: Data?, contentType: String, query: [URLQueryItem]) async throws -> Data {
                if path == "friend-sharing" && method == "GET" {
                    pollCount += 1
                    return Data("{\"outgoing\":[],\"riders\":[],\"serverTime\":1000.0}".utf8)
                }
                if path == "friend-sharing" && method == "DELETE" {
                    deleteCount += 1
                    return Data("{\"ok\":true}".utf8)
                }
                return Data("{}".utf8)
            }
            func socket(rideID: String) async throws -> any SocialSocket { throw SocialFailure.unavailable }
        }

        let network = FriendNetworkFixture()
        let friendLive = FriendLiveService(
            client: network,
            pollNanoseconds: 10_000_000,
            idlePollNanoseconds: 10_000_000
        )
        @MainActor
        final class CapabilityStateFixture {
            var generation = UUID()
            var signedIn = true
            var owner: String? = "rider-1"
            var latestCapabilities = SocialCapabilities()
            var clearedPhotosCount = 0
            var groupResetCount = 0
            var stopGroupHeld: CheckedContinuation<Void, Never>?
            var holdStopGroup = false
        }

        let state = CapabilityStateFixture()
        let controller = SocialCapabilityController(
            isSignedIn: { state.signedIn },
            currentGeneration: { state.generation },
            currentOwner: { state.owner },
            onCapabilitiesChanged: { state.latestCapabilities = $0 },
            clearPhotos: { state.clearedPhotosCount += 1 },
            stopGroupSharing: {
                if state.holdStopGroup {
                    state.holdStopGroup = false
                    await withCheckedContinuation { state.stopGroupHeld = $0 }
                }
            },
            resetGroupRide: { state.groupResetCount += 1 },
            startFriendLive: { uid in
                friendLive.setApplicationActive(true)
                friendLive.start(owner: uid)
            },
            stopFriendLive: {
                await friendLive.stopAll()
            }
        )

        var baseline = SocialCapabilities()
        baseline.groups = true
        baseline.media = true
        baseline.friendSharing = false
        let applied = await controller.applyHTTP(baseline, generation: state.generation)
        require(applied == baseline && state.latestCapabilities == baseline && network.pollCount == 0,
                "PS-007: HTTP capabilities apply before returning and keep FriendLiveService stopped when disabled")

        // Rollout via group socket snapshot enables friendSharing while directory cache is fresh.
        var enabled = baseline
        enabled.friendSharing = true
        controller.applyLiveSnapshot(enabled)
        try await wait { network.pollCount >= 1 }
        require(state.latestCapabilities.friendSharing,
                "PS-007: changed live snapshot starts FriendLiveService immediately without waiting for directory expiry")

        // Rollback via group socket snapshot disables media and friendSharing.
        var disabled = enabled
        disabled.media = false
        disabled.friendSharing = false
        controller.applyLiveSnapshot(disabled)
        require(state.clearedPhotosCount == 1 && !state.latestCapabilities.media,
                "PS-007: changed live snapshot clears photos when media becomes false")
        for _ in 0..<10 { await Task.yield() }
        let pollsAfterStop = network.pollCount
        try await Task.sleep(nanoseconds: 35_000_000)
        require(network.pollCount == pollsAfterStop,
                "PS-007: changed live snapshot stops FriendLiveService when friendSharing becomes false")

        // Rapid flip false -> true fences out the late stop task.
        controller.applyLiveSnapshot(enabled)
        try await wait { network.pollCount > pollsAfterStop }
        controller.applyLiveSnapshot(disabled)
        controller.applyLiveSnapshot(enabled)
        let pollsAfterReenable = network.pollCount
        try await wait { network.pollCount > pollsAfterReenable }

        // Same-account live snapshot superseding an in-flight HTTP apply fences stale side effects.
        state.holdStopGroup = true
        var noGroups = SocialCapabilities()
        noGroups.groups = false
        noGroups.friendSharing = true
        let sameGen = state.generation
        let supersededHTTP = Task { await controller.applyHTTP(noGroups, generation: sameGen) }
        try await wait { state.stopGroupHeld != nil }
        controller.applyLiveSnapshot(disabled)
        for _ in 0..<10 { await Task.yield() }
        let pollsAfterSupersedeStop = network.pollCount
        state.stopGroupHeld?.resume(); state.stopGroupHeld = nil
        let supersededResult = await supersededHTTP.value
        try await Task.sleep(nanoseconds: 35_000_000)
        require(supersededResult == disabled && state.groupResetCount == 0 && network.pollCount == pollsAfterSupersedeStop,
                "PS-007: late HTTP reconciliation superseded by a newer snapshot cannot start stale sharing")

        // Account change while HTTP apply is awaiting fences out stale side effects.
        state.holdStopGroup = true
        let oldGen = state.generation
        let staleHTTP = Task { await controller.applyHTTP(noGroups, generation: oldGen) }
        try await wait { state.stopGroupHeld != nil }
        state.generation = UUID()
        state.owner = "rider-2"
        controller.reset()
        friendLive.reset()
        let pollsBeforeStaleResume = network.pollCount
        state.stopGroupHeld?.resume(); state.stopGroupHeld = nil
        let staleResult = await staleHTTP.value
        try await Task.sleep(nanoseconds: 35_000_000)
        require(staleResult == nil && state.groupResetCount == 0 && network.pollCount == pollsBeforeStaleResume,
                "PS-007: stale capability reconciliation cannot reset groups or start sharing across an account change")
        state.signedIn = false
        friendLive.reset()
    }
}
