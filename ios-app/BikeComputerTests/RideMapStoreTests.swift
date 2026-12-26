import Foundation
import SwiftUI
import UIKit

/// Stands in for Health and MapKit: counts what the store asks for and, while
/// `isHolding`, keeps every read open until the test lets it go. The question
/// and the drawings can be held the same way.
@MainActor
private final class RideMapSourceDouble {
    private struct Held {
        let ride: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    var isHolding = false
    var isAccessAsked = true
    /// What the rider does with the question: false closes it unanswered.
    var answersQuestion = true
    var problems: [UUID: any Error] = [:]
    var photoFails = false
    var holdsQuestion = false
    var holdsDrawings = false
    private(set) var questions = 0
    private(set) var reads: [UUID] = []
    private(set) var drawings: [SavedRoutePhotoKind] = []
    private(set) var active = 0
    private(set) var mostActive = 0
    private var held: [Held] = []
    private var heldQuestions: [CheckedContinuation<Void, Never>] = []
    private var heldDrawings: [(kind: SavedRoutePhotoKind, continuation: CheckedContinuation<Void, Never>)] = []

    var source: RideMapStore.Source {
        RideMapStore.Source(
            accessNotAsked: { await MainActor.run { !self.isAccessAsked } },
            askForAccess: { await self.ask() },
            track: { try await self.read($0) },
            photo: { try await self.draw($0, $1) }
        )
    }

    private func ask() async {
        questions += 1
        if holdsQuestion { await withCheckedContinuation { heldQuestions.append($0) } }
        if answersQuestion { isAccessAsked = true }
    }

    private func read(_ ride: StravaRideUploadCandidate) async throws -> RideMapTrack {
        reads.append(ride.workoutID)
        active += 1
        mostActive = max(mostActive, active)
        defer { active -= 1 }
        // Health looks at the access when the read begins.
        let isRefused = !isAccessAsked
        if isHolding {
            await withCheckedContinuation { held.append(Held(ride: ride.workoutID, continuation: $0)) }
        }
        if let problem = problems[ride.workoutID] { throw problem }
        if isRefused { throw RideMapProblem.accessNotAsked }
        return try RideMapTrack(ride: ride, parts: [RideMapStoreTests.line(0..<3)])
    }

    private func draw(_ track: RideMapTrack, _ kind: SavedRoutePhotoKind) async throws -> SavedRoutePhoto {
        drawings.append(kind)
        // A drawing begun offline fails, also when it ends online.
        let fails = photoFails
        if holdsDrawings { await withCheckedContinuation { heldDrawings.append((kind, $0)) } }
        if fails { throw SavedRoutePhotoError.blankMap }
        let context = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        return SavedRoutePhoto(image: context.makeImage()!, scale: 1)
    }

    func release(_ ride: UUID? = nil) {
        let ready = held.filter { ride == nil || $0.ride == ride }
        held.removeAll { ride == nil || $0.ride == ride }
        for item in ready { item.continuation.resume() }
    }

    func answer() {
        let ready = heldQuestions
        heldQuestions = []
        for question in ready { question.resume() }
    }

    func releaseDrawings(_ kind: SavedRoutePhotoKind) {
        let ready = heldDrawings.filter { $0.kind == kind }
        heldDrawings.removeAll { $0.kind == kind }
        for item in ready { item.continuation.resume() }
    }
}

/// Runs the ride sheet's model as its view does. `update` stands for a SwiftUI
/// update, so a test decides how late the sheet hears of something.
@MainActor
private final class RideMapSheetDouble {
    let detail = RideMapDetail()
    let ride: StravaRideUploadCandidate
    private let maps: RideMapStore
    private var request: RideMapDetail.Request?
    private var revision: Int
    private var task: Task<Void, Never>?
    private(set) var loads = 0

    init(_ ride: StravaRideUploadCandidate, maps: RideMapStore) {
        self.ride = ride
        self.maps = maps
        revision = maps.accessRevision
    }

    func update() {
        if maps.accessRevision != revision {
            revision = maps.accessRevision
            detail.accessChanged(revision)
        }
        guard detail.request != request else { return }
        request = detail.request
        loads += 1
        task?.cancel()
        task = Task { await detail.load(ride, from: maps) }
    }

    func settled() async { await task?.value }

    /// The app's own order: the store is emptied and the sheet hears of it.
    func leaveApp() async {
        detail.phaseChanged(isInBackground: true)
        maps.clear()
        update()
        await settled()
    }

    func returnToApp() {
        detail.phaseChanged(isInBackground: false)
        update()
    }
}

@MainActor
private final class RideMapClock {
    var now = ContinuousClock().now
}

@MainActor
enum RideMapStoreTests {
    private static var checks = 0

    static func run() async throws -> Int {
        try testTrack()
        try testHeldPreviewOutlivesItsCard()
        try await testLimitsAndPriority()
        try await testSharedAndReusedThumbnails()
        try await testCancellation()
        try await testBackground()
        try await testAccessQuestion()
        try await testRetries()
        try await testDetailFailures()
        try await testRowFollowsAMapDrawnAgain()
        try await testLateHealthAnswer()
        try await testSheetInTheBackground()
        try await testRefusedShowOnMap()
        testFirmwareDot()
        try testWiring()
        return checks
    }

    private static func check(_ condition: Bool, _ message: String) {
        precondition(condition, message)
        checks += 1
    }

    /// Lets the store's tasks run until the condition holds.
    private static func until(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<2_000 where !condition() { try await Task.sleep(for: .milliseconds(1)) }
        check(condition(), message)
    }

    /// Long enough for work that must not happen to show itself.
    private static func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }

    private static func ride() -> StravaRideUploadCandidate {
        StravaRideUploadCandidate(
            workoutID: UUID(), startDate: Date(timeIntervalSince1970: 1_800_000_000),
            endDate: Date(timeIntervalSince1970: 1_800_003_600), activeDuration: 3_600, distanceMeters: 20_000
        )
    }

    nonisolated static func line(
        _ steps: Range<Int>, latitude: Double = 48, longitude: Double = 8
    ) -> [StravaRideFileWriter.Point] {
        steps.map {
            StravaRideFileWriter.Point(
                time: Date(timeIntervalSince1970: 1_800_000_000 + Double($0)),
                latitude: latitude + Double($0) * 0.001, longitude: longitude
            )
        }
    }

    private static func store(
        _ health: RideMapSourceDouble, clock: RideMapClock? = nil,
        capacity: Int = 60, settle: Duration = .zero
    ) -> RideMapStore {
        let clock = clock ?? RideMapClock()
        return RideMapStore(source: health.source, capacity: capacity, settle: settle, now: { clock.now })
    }

    private static func problem(_ body: () async throws -> Void) async -> RideMapProblem? {
        do { try await body() } catch { return error as? RideMapProblem }
        return nil
    }

    private static func testTrack() throws {
        let ride = ride()
        let still = [StravaRideFileWriter.Point](repeating: line(0..<1)[0], count: 4)
        let track = try RideMapTrack(ride: ride, parts: [line(0..<3), still, line(10..<12)])
        check(track.segments.map(\.count) == [3, 2], "Each stretch between pauses is a line, a standstill is none")
        do {
            _ = try RideMapTrack(ride: ride, parts: [still, []])
            check(false, "A ride that never moves has no track")
        } catch {
            check(error as? RideMapProblem == .noTrack, "A ride that never moves has no track")
        }
        let shanghai = try RideMapTrack(ride: ride, parts: [line(0..<2, latitude: 31.2, longitude: 121.5)])
        let shifted = CoordinateConverter.wgs84ToGCJ02(lat: 31.2, lon: 121.5)
        check(shanghai.segments[0][0] == RouteCoordinateV1(latitude: shifted.lat, longitude: shifted.lon),
              "Mainland China is shifted for Apple Maps exactly once")
    }

    /// UI-07: the card of an expired Strava route goes before the library
    /// removes the route. What waits for the map follows the held preview.
    private static func testHeldPreviewOutlivesItsCard() throws {
        let deadline = Date(timeIntervalSince1970: 1_800_000_000)
        let line = try RideMapPreview(RideMapTrack(ride: ride(), parts: [line(0..<3)]))!
        let route = SavedRouteMapPreview(
            identity: WatchRouteIdentityV1(routeID: UUID(), revision: 1, contentHash: "a"),
            displayName: "Canal", sourceLabel: "Start", destinationLabel: "Finish", distanceMeters: 300,
            providerID: "strava", attribution: "Strava", sourceURL: nil, createdAt: deadline,
            deleteAfter: deadline, climb: nil, overlay: line.overlay
        )
        var held: MainMapPreview? = .route(route)
        let id = held?.id
        check(held?.isVisible(isBlocked: false, now: deadline.addingTimeInterval(-1)) == true, "Shown until it expires")
        check(held?.isVisible(isBlocked: false, now: deadline) == false, "An expired route is hidden at once")
        check(id != nil && held?.id == id, "Hiding the card is not yet a change to act on")
        held = nil
        check(held?.id != id, "Removing the held route is")
        let ride = MainMapPreview.ride(line)
        check(ride.isVisible(isBlocked: false) && !ride.isVisible(isBlocked: true), "Navigation hides a ride")
        check(try MainMapPreview.ride(RideMapPreview(RideMapTrack(ride: line.ride, parts: [Self.line(0..<3)]))!).id
              != ride.id, "Showing the same ride again is a new preview")
    }

    private static func testLimitsAndPriority() async throws {
        let health = RideMapSourceDouble()
        health.isHolding = true
        let store = store(health)
        let rides = (0..<6).map { _ in ride() }
        let rows = rides.map { ride in Task { await store.thumbnail(for: ride) } }
        try await until("Two thumbnails read at once") { health.active == 2 }
        try await settle()
        check(health.reads.count == 2, "The others wait for a slot")

        let opened = ride()
        let detail = Task { try await store.track(for: opened, mayAsk: true) }
        try await until("The opened ride has a slot of its own") { health.reads.last == opened.workoutID }
        let second = ride()
        let next = Task { try await store.track(for: second, mayAsk: true) }
        try await settle()
        check(health.active == 3 && health.reads.count == 3, "Never more than three reads together")
        health.release(health.reads[0])
        try await until("An opened ride goes before waiting thumbnails") { health.reads.last == second.workoutID }
        health.isHolding = false
        health.release()
        for row in rows { check(await row.value != nil, "Every row gets its map") }
        _ = try await (detail.value, next.value)
        check(health.mostActive == 3 && health.reads.count == 8, "The limit held and nothing was read twice")
    }

    private static func testSharedAndReusedThumbnails() async throws {
        let health = RideMapSourceDouble()
        health.isHolding = true
        let store = store(health, capacity: 2)
        let first = ride()
        let rows = (0..<3).map { _ in Task { await store.thumbnail(for: first) } }
        try await until("One read is under way") { health.reads.count == 1 }
        try await settle()
        health.isHolding = false
        health.release()
        for row in rows { check(await row.value != nil, "Rows of one ride share its map") }
        _ = await store.thumbnail(for: first)
        check(health.reads.count == 1 && health.drawings == [.thumbnail], "A map in memory is used again")
        check(store.cachedThumbnail(first.workoutID) != nil, "It is there for the first frame")
        _ = await store.thumbnail(for: first, kind: .grid)
        _ = await store.thumbnail(for: first, kind: .grid)
        check(health.drawings == [.thumbnail, .grid] && store.cachedThumbnail(first.workoutID, kind: .grid) != nil,
              "Grid and list reuse their own resolutions")
        check(store.cachedThumbnail(first.workoutID) != nil, "The grid keeps the list version available")
        let others = [ride(), ride()]
        _ = await store.thumbnail(for: others[0])
        _ = await store.thumbnail(for: first)
        _ = await store.thumbnail(for: others[1])
        check(store.cachedThumbnail(first.workoutID) != nil && store.cachedThumbnail(others[0].workoutID) == nil,
              "Memory stays bounded, the least recently used map goes")
    }

    private static func testCancellation() async throws {
        let health = RideMapSourceDouble()
        let slow = store(health, settle: .milliseconds(20))
        let passed = Task { await slow.thumbnail(for: ride()) }
        passed.cancel()
        check(await passed.value == nil && health.reads.isEmpty, "A row scrolled past never reaches Health")

        health.isHolding = true
        let store = store(health)
        let shared = ride()
        let leaving = Task { await store.thumbnail(for: shared) }
        let staying = Task { await store.thumbnail(for: shared) }
        try await until("The shared read started") { health.reads.count == 1 }
        leaving.cancel()
        try await settle()
        health.release()
        check(await staying.value != nil, "One row leaving keeps the read for the other")

        let left = ride()
        let only = Task { await store.thumbnail(for: left) }
        try await until("The next read started") { health.reads.count == 2 }
        only.cancel()
        try await settle()
        let back = Task { await store.thumbnail(for: left) }
        try await until("A row that comes back starts again") { health.reads.count == 3 }
        health.isHolding = false
        health.release()
        check(await back.value != nil && store.cachedThumbnail(left.workoutID) != nil, "and gets its map")
        check(store.attempts.isEmpty, "Leaving is not a failure")

        // Waiting for a slot can be given up too.
        health.isHolding = true
        let busy = (0..<3).map { _ in Task { try await store.track(for: ride(), mayAsk: false) } }
        try await until("Every slot is taken") { health.active == 3 }
        let reads = health.reads.count
        let closed = Task { try await store.track(for: ride(), mayAsk: false) }
        try await settle()
        closed.cancel()
        do { _ = try await closed.value; check(false, "A closed sheet stops waiting") } catch {
            check(error is CancellationError && health.reads.count == reads, "A closed sheet stops waiting")
        }
        health.isHolding = false
        health.release()
        for task in busy { _ = try await task.value }
        check(await store.thumbnail(for: ride()) != nil, "Every slot is free again")
    }

    private static func testBackground() async throws {
        let health = RideMapSourceDouble()
        let store = store(health)
        let kept = ride()
        _ = await store.thumbnail(for: kept)
        health.isHolding = true
        let running = ride()
        let row = Task { await store.thumbnail(for: running) }
        try await until("A read is under way") { health.reads.count == 2 }
        store.clear()
        health.isHolding = false
        health.release()
        check(await row.value == nil, "Work from before the background gives no map")
        check(store.cachedThumbnail(kept.workoutID) == nil && store.cachedThumbnail(running.workoutID) == nil,
              "No ride map stays in memory")
        check(await store.thumbnail(for: kept) != nil && health.reads.count == 3, "It is read again afterwards")

        // Access can go in the Health app: an open sheet's read from before
        // that must not come back with a track, a map or a message.
        func isDropped(_ body: @escaping () async throws -> Void) async throws -> Bool {
            health.isHolding = true
            let reads = health.reads.count
            let task = Task { try await body() }
            try await until("The sheet's read is under way") { health.reads.count == reads + 1 }
            store.clear()
            health.isHolding = false
            health.release()
            do { try await task.value } catch { return error is CancellationError }
            return false
        }
        let opened = ride()
        check(try await isDropped { _ = try await store.track(for: opened, mayAsk: true) },
              "A track read across the background is dropped")
        health.problems[opened.workoutID] = RideMapProblem.notFound
        check(try await isDropped { _ = try await store.track(for: opened, mayAsk: true) },
              "and so is an old reason why there is none")
        check(await problem { _ = try await store.track(for: opened, mayAsk: false) } == .notFound,
              "On return the ride is read as Health has it now")
        check(health.questions == 0 && store.attempts.isEmpty, "Coming back asks nothing")
    }

    private static func testAccessQuestion() async throws {
        let health = RideMapSourceDouble()
        health.isAccessAsked = false
        let store = store(health)
        let first = ride()
        health.problems[first.workoutID] = RideMapProblem.accessNotAsked
        check(await store.thumbnail(for: first) == nil && health.questions == 0, "A thumbnail never asks for access")
        check(await problem { _ = try await store.track(for: first, mayAsk: false) } == .accessNotAsked
              && health.questions == 0, "Neither does a reload nobody tapped for")

        health.answersQuestion = false
        check(await problem { _ = try await store.track(for: first, mayAsk: true) } == .accessNotAsked
              && health.questions == 1, "A question closed without an answer can be asked again")
        health.answersQuestion = true
        health.problems = [:]
        _ = try await store.track(for: first, mayAsk: true)
        check(health.questions == 2, "The rider's tap asks before the ride is read")
        _ = try await store.track(for: first, mayAsk: true)
        check(health.questions == 2, "An answered question never comes back")
        check(store.accessRevision == 2, "The list hears of each question")
    }

    private static func testRetries() async throws {
        let health = RideMapSourceDouble()
        let clock = RideMapClock()
        let store = store(health, clock: clock)
        let late = ride(), indoor = ride()
        health.problems = [late.workoutID: RideMapProblem.syncing, indoor.workoutID: RideMapProblem.noTrack]
        _ = await store.thumbnail(for: late)
        _ = await store.thumbnail(for: indoor)
        _ = await store.thumbnail(for: late)
        store.retryMissing()
        check(health.reads.count == 2 && store.attempts.isEmpty, "A ride that just failed is not read in a loop")
        clock.now = clock.now.advanced(by: .seconds(16))
        store.retryMissing()
        check(store.attempts == [late.workoutID: 1], "Later the missing route gets another look, a ride without GPS does not")
        _ = await store.thumbnail(for: late)
        store.accessChanged()
        check(store.attempts == [late.workoutID: 2, indoor.workoutID: 1], "New access looks at every missing map at once")

        // The sheet found the route the row had given up on.
        _ = await store.thumbnail(for: late)
        health.problems = [:]
        _ = try await store.track(for: late, mayAsk: true)
        check(store.attempts[late.workoutID] == 3, "The row follows")
        check(await store.thumbnail(for: late) != nil, "and has its map")

        // Access arrives while a thumbnail is still being refused.
        let refused = ride()
        health.problems[refused.workoutID] = RideMapProblem.accessNotAsked
        health.isHolding = true
        let row = Task { await store.thumbnail(for: refused) }
        try await until("The refused read started") { health.reads.last == refused.workoutID }
        store.accessChanged()
        health.release()
        _ = await row.value
        check(store.attempts[refused.workoutID] == 1, "A read from before the answer is made again")
    }

    private static func testDetailFailures() async throws {
        let health = RideMapSourceDouble()
        let store = store(health)
        let opened = ride()
        for expected in [RideMapProblem.noTrack, .syncing, .notFound, .unreadable] {
            health.problems[opened.workoutID] = expected
            check(await problem { _ = try await store.track(for: opened, mayAsk: true) } == expected, "\(expected) reaches the sheet")
        }
        health.problems[opened.workoutID] = URLError(.unknown)
        check(await problem { _ = try await store.track(for: opened, mayAsk: true) } == .unreadable,
              "Any other Health error is one the rider can retry")
        check(!RideMapProblem.noTrack.canRetry && RideMapProblem.syncing.canRetry && RideMapProblem.accessNotAsked.canRetry,
              "Only a ride without GPS has nothing to retry")

        health.problems = [:]
        health.photoFails = true
        let track = try await store.track(for: opened, mayAsk: true)
        let reads = health.reads.count
        do { _ = try await store.photo(of: track); check(false, "Offline there is no map") } catch {
            check(error is SavedRoutePhotoError, "Offline there is no map, but the track is here")
        }
        health.photoFails = false
        _ = try await store.photo(of: track)
        check(health.reads.count == reads && health.drawings.suffix(2) == [.detail, .detail],
              "Trying the map again does not read Health again")
    }

    /// UI-09: offline neither the row nor the sheet gets a map. When the sheet
    /// has one again, the row follows.
    private static func testRowFollowsAMapDrawnAgain() async throws {
        let health = RideMapSourceDouble()
        let store = store(health)
        let opened = ride(), other = ride()
        let key = opened.workoutID
        health.photoFails = true
        check(await store.thumbnail(for: opened) == nil, "Offline the row has no map")
        _ = await store.thumbnail(for: other)
        let sheet = RideMapSheetDouble(opened, maps: store)
        sheet.update()
        await sheet.settled()
        check(sheet.detail.photoFailed && sheet.detail.track != nil && sheet.detail.problem == nil,
              "The sheet has the track but no map")
        check(await store.thumbnail(for: opened) == nil, "The row fails again")
        let attempts = store.attempts[key, default: 0], reads = health.reads.count

        // Still offline: the row is left alone.
        sheet.detail.retry()
        sheet.update()
        await sheet.settled()
        check(sheet.detail.photoFailed && store.attempts[key, default: 0] == attempts && health.reads.count == reads,
              "Another failed map asks nothing of the row or Health")

        health.photoFails = false
        sheet.detail.retry()
        sheet.update()
        await sheet.settled()
        check(sheet.detail.photo != nil && health.reads.count == reads, "The map comes from the track already read")
        check(store.attempts[key] == attempts + 1 && store.attempts[other.workoutID] == nil,
              "The row of this ride gets one more look, no other")
        check(await store.thumbnail(for: opened) != nil && health.reads.count == reads + 1, "and has its map after one read")
        _ = try await store.photo(of: sheet.detail.track!)
        check(store.attempts[key] == attempts + 1, "A row that has its map is not started again")
        check(health.questions == 0 && store.accessRevision == 0, "None of it asks for access")

        // The row's own drawing began offline and is still under way.
        let late = ride()
        let track = try await store.track(for: late, mayAsk: false)
        health.holdsDrawings = true
        health.photoFails = true
        let drawings = health.drawings.count
        let row = Task { await store.thumbnail(for: late) }
        try await until("The row's drawing is under way") { health.drawings.count == drawings + 1 }
        health.photoFails = false
        let map = Task { try await store.photo(of: track) }
        try await until("The sheet draws beside it") { health.drawings.count == drawings + 2 }
        health.releaseDrawings(.detail)
        _ = try await map.value
        check(store.attempts[late.workoutID] == nil, "A row still trying is not started twice")
        health.photoFails = true
        health.releaseDrawings(.thumbnail)
        check(await row.value == nil && store.attempts[late.workoutID] == 1, "Its late failure is worth one more look")
        health.holdsDrawings = false
        check(await store.thumbnail(for: late) == nil && store.attempts[late.workoutID] == 1,
              "Failing once more ends it: there is no loop")
        let after = health.drawings.count
        _ = await store.thumbnail(for: late)
        check(health.drawings.count == after && health.mostActive <= 3, "The pause between tries still holds")
    }

    /// UI-10: the rider leaves with the Health question open, returns, and
    /// answers only then.
    private static func testLateHealthAnswer() async throws {
        func leaveWithQuestionOpen() async throws -> (RideMapSourceDouble, RideMapStore, RideMapSheetDouble) {
            let health = RideMapSourceDouble()
            health.isAccessAsked = false
            health.holdsQuestion = true
            let store = store(health)
            let sheet = RideMapSheetDouble(ride(), maps: store)
            sheet.update()
            try await until("Opening the ride asks") { health.questions == 1 }
            await sheet.leaveApp()
            check(health.reads.isEmpty, "Nothing is read while the question is open")
            return (health, store, sheet)
        }

        do {
            let (health, store, sheet) = try await leaveWithQuestionOpen()
            sheet.returnToApp()
            await sheet.settled()
            check(sheet.detail.problem == .accessNotAsked && health.questions == 1, "Back in the app nothing asks again")
            let loads = sheet.loads, reads = health.reads.count
            sheet.update()
            check(sheet.loads == loads, "Without an answer the sheet waits")
            health.answer()
            try await until("The answer arrives") { store.accessRevision == 1 }
            sheet.update()
            check(sheet.detail.problem == nil && sheet.detail.isLoading, "The old request for access goes at once")
            await sheet.settled()
            check(sheet.detail.photo != nil && health.questions == 1, "The map appears without a tap or a question")
            sheet.update()
            sheet.update()
            await sheet.settled()
            check(sheet.loads == loads + 1 && health.reads.count == reads + 1, "One answer is one read")
        }
        do {
            // The answer comes while the read after the return is under way.
            let (health, store, sheet) = try await leaveWithQuestionOpen()
            health.isHolding = true
            sheet.returnToApp()
            try await until("The ride is read again") { health.reads.count == 1 }
            let loads = sheet.loads
            health.answer()
            try await until("The answer arrives in the middle") { store.accessRevision == 1 }
            sheet.update()
            check(sheet.loads == loads, "A read under way is not started twice")
            health.isHolding = false
            health.release()
            await sheet.settled()
            check(sheet.detail.photo != nil && health.reads.count == 2 && health.questions == 1,
                  "The refusal from before the answer is read again")
            sheet.update()
            check(sheet.loads == loads, "and the sheet, hearing of it late, has nothing left to do")
        }
        do {
            // The answer comes in the background.
            let (health, store, sheet) = try await leaveWithQuestionOpen()
            let loads = sheet.loads
            health.answer()
            try await until("The answer arrives in the background") { store.accessRevision == 1 }
            sheet.update()
            check(sheet.loads == loads && health.reads.isEmpty, "Nothing is read in the background")
            sheet.returnToApp()
            await sheet.settled()
            sheet.update()
            check(sheet.detail.photo != nil && sheet.loads == loads + 1 && health.reads.count == 1,
                  "The return reads the ride once")
        }
        do {
            // Refused, or closed without an answer: no loop either way.
            let (health, store, sheet) = try await leaveWithQuestionOpen()
            health.answersQuestion = false
            sheet.returnToApp()
            await sheet.settled()
            health.answer()
            try await until("The question is gone") { store.accessRevision == 1 }
            sheet.update()
            await sheet.settled()
            let loads = sheet.loads
            sheet.update()
            check(sheet.detail.problem == .accessNotAsked && sheet.loads == loads && health.questions == 1,
                  "Without an answer the button stays, for the rider to tap")
            health.holdsQuestion = false
            health.answersQuestion = true
            sheet.detail.retry()
            sheet.update()
            await sheet.settled()
            sheet.update()
            check(sheet.detail.photo != nil && health.questions == 2 && sheet.loads == loads + 1,
                  "Their tap asks once and reads once")
        }
        do {
            // The sheet's own question must not start a second read either.
            let health = RideMapSourceDouble()
            health.isAccessAsked = false
            let store = store(health)
            let sheet = RideMapSheetDouble(ride(), maps: store)
            health.problems[sheet.ride.workoutID] = RideMapProblem.notFound
            sheet.update()
            await sheet.settled()
            sheet.update()
            await sheet.settled()
            check(sheet.detail.problem == .notFound && sheet.loads == 1 && health.reads.count == 1,
                  "An answer the problem already knows of changes nothing")
            // Turn On in the upload settings, say, while the problem shows.
            health.problems = [:]
            store.accessChanged()
            sheet.update()
            await sheet.settled()
            check(sheet.detail.photo != nil && sheet.loads == 2 && health.questions == 1, "A newer one does")
            health.problems[sheet.ride.workoutID] = RideMapProblem.noTrack
            let indoor = RideMapSheetDouble(sheet.ride, maps: store)
            indoor.update()
            await indoor.settled()
            store.accessChanged()
            indoor.update()
            check(indoor.detail.problem == .noTrack && indoor.loads == 1, "No access gives a ride without GPS a map")
        }
    }

    /// UI-12, and what an open sheet keeps across the background.
    private static func testSheetInTheBackground() async throws {
        let health = RideMapSourceDouble()
        let store = store(health)
        let opened = ride()
        for fails in [true, false] {
            let track = try await store.track(for: opened, mayAsk: false)
            health.holdsDrawings = true
            health.photoFails = fails
            let drawings = health.drawings.count
            let map = Task { try await store.photo(of: track) }
            try await until("The large map is being drawn") { health.drawings.count == drawings + 1 }
            store.clear()
            health.holdsDrawings = false
            health.releaseDrawings(.detail)
            var ending: (any Error)?
            do { _ = try await map.value } catch { ending = error }
            check(ending is CancellationError, "Neither a map nor its error outlives the background")
            check(store.attempts.isEmpty, "and no row follows it")
        }
        health.photoFails = true
        do { _ = try await store.photo(of: store.track(for: opened, mayAsk: false)); check(false, "It fails") } catch {
            check(error is SavedRoutePhotoError, "Without a visit to the background the error is told")
        }

        health.photoFails = false
        let sheet = RideMapSheetDouble(opened, maps: store)
        sheet.update()
        await sheet.settled()
        check(sheet.detail.photo != nil, "The sheet shows the ride")
        await sheet.leaveApp()
        check(sheet.detail.track == nil && sheet.detail.photo == nil, "The background takes the ride from the sheet")
        health.holdsDrawings = true
        health.photoFails = true
        let drawings = health.drawings.count
        sheet.returnToApp()
        try await until("It is drawn again on return") { health.drawings.count == drawings + 1 }
        await sheet.leaveApp()
        health.holdsDrawings = false
        health.photoFails = false
        health.releaseDrawings(.detail)
        try await settle()
        check(!sheet.detail.photoFailed && sheet.detail.problem == nil, "An error from before leaves no message")
        sheet.returnToApp()
        await sheet.settled()
        check(sheet.detail.photo != nil && health.questions == 0, "The sheet starts over without asking")

        // Leaving and returning between two updates is still a new read.
        let loads = sheet.loads
        sheet.detail.phaseChanged(isInBackground: true)
        sheet.detail.phaseChanged(isInBackground: false)
        sheet.update()
        check(sheet.loads == loads + 1, "A short visit to the background is not missed")
        await sheet.settled()
    }

    /// UI-11: navigation took the map between the last update and the tap.
    private static func testRefusedShowOnMap() async throws {
        var isTaken = false
        var shown = 0
        // The main screen makes a new action with each of its updates.
        func action() -> RideMapAction {
            RideMapAction(isBlocked: isTaken, show: { _ in
                if !isTaken { shown += 1 }
                return !isTaken
            })
        }
        let sheet = RideMapSheetDouble(ride(), maps: store(RideMapSourceDouble()))
        let detail = sheet.detail
        var current = action()
        isTaken = true
        detail.show(on: current)
        check(!detail.isBlocked(current), "Without a track there is nothing to refuse")
        isTaken = false
        sheet.update()
        await sheet.settled()

        isTaken = true
        detail.show(on: current)
        check(detail.isBlocked(current) && shown == 0, "A tap that comes too late says why")
        current = action()
        check(detail.isBlocked(current), "The reason stays while the map is taken")
        isTaken = false
        current = action()
        check(!detail.isBlocked(current), "and goes when it is free")

        // The map was taken and free again before the screen updated once.
        isTaken = true
        detail.show(on: current)
        isTaken = false
        check(detail.isBlocked(current), "Until the update the tap has its reason")
        current = action()
        check(!detail.isBlocked(current), "The first update clears it, though it never saw the map taken")

        // Refused, freed, and tapped again before any update.
        isTaken = true
        detail.show(on: current)
        isTaken = false
        detail.show(on: current)
        check(shown == 1 && !detail.isBlocked(current), "A second tap that works leaves no reason behind")
        isTaken = true
        check(detail.isBlocked(action()), "Later navigation blocks the map as before")
    }

    /// UI-04: the rail clips its content to a rounded shape.
    private static func testFirmwareDot() {
        let rail = RoundedRectangle(cornerRadius: MapControlBadgeLayout.railCornerRadius, style: .continuous)
            .path(in: CGRect(x: 0, y: 0, width: MapControlBadgeLayout.cellSize.width, height: 200))
        func isInside(_ frame: CGRect) -> Bool {
            (0..<360).allSatisfy { degree in
                let angle = Double(degree) * .pi / 180
                return rail.contains(CGPoint(
                    x: frame.midX + frame.width / 2 * cos(angle), y: frame.midY + frame.height / 2 * sin(angle)
                ))
            }
        }
        check(isInside(MapControlBadgeLayout.photoDotFrame), "The whole dot shows on the rider's photo")
        check(!isInside(MapControlBadgeLayout.photoDotFrame.offsetBy(dx: 4, dy: -4)), "The gear's place would cut it")
        let cell = MapControlBadgeLayout.cellSize
        let gear = UIImage(systemName: "gearshape.fill", withConfiguration: UIImage.SymbolConfiguration(
            pointSize: 16, weight: .semibold))?.size ?? CGSize(width: 24, height: 24)
        let offset = MapControlBadgeLayout.offset(onPhoto: false), dot = MapControlBadgeLayout.dotDiameter
        check(isInside(CGRect(
            x: (cell.width + gear.width) / 2 - dot + offset.width,
            y: (cell.height - gear.height) / 2 + offset.height, width: dot, height: dot
        )), "The whole dot shows on the gear")
    }

    /// What only the app target compiles.
    private static func testWiring() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOfFile: "ios-app/BikeComputer/BikeComputer/" + path, encoding: .utf8)
                .filter { !$0.isWhitespace }
        }
        let content = try source("ContentView.swift")
        check(content.contains(".onChange(of:mapPreview?.id){identityindevicePromptReleasedSavedRoute=nilifidentity==nil{synchronizeRideMetricsSheet()}}"),
              "Workout controls return when the held preview is removed")
        let settings = try source("Views/SettingsView.swift")
        check(settings.contains("iffocusedSavedMapFilename==nil&&focusedSavedRouteID==nil{SettingsJumpBar")
              && settings.contains("focusedRouteID:$focusedSavedRouteID"),
              "The jump bar makes room while a map or a route is renamed")
        let views = try source("Views/RideMapViews.swift")
        let thumbnail = views.components(separatedBy: "structRideMapThumbnail:View{").last?
            .components(separatedBy: "structRideMapSheet:View{").first ?? ""
        check(thumbnail.contains("maps.thumbnail(for:ride,kind:kind)") && !thumbnail.contains("mayAsk"),
              "The thumbnail has no way to open the Health question")
        check(views.contains(".task(id:detail.request){awaitdetail.load(ride,from:maps)}")
              && views.contains(".onChange(of:phase){detail.phaseChanged(isInBackground:$0==.background)}")
              && views.contains(".onChange(of:maps.accessRevision){detail.accessChanged($0)}"),
              "The sheet runs its model on each request, visit to the background and answer")
        check(views.contains("ifdetail.isBlocked(mapAction){status(") && views.contains("Button{detail.show(on:mapAction)}")
              && content.contains("rideMapAction:RideMapAction(isBlocked:rideMapIsBlocked,show:showRideMap)"),
              "The main screen hands over a new action with each update")
        // Every Health question of the rides screens, Turn On in the upload
        // settings included, goes through this one function.
        let service = try source("Services/StravaRideUploadService.swift")
        check(service.contains("tryawaithealthReader.requestReadAccess()onHealthAccess()}"),
              "Each answer about Health access is announced")
        let section = try source("Views/StravaRidesSection.swift")
        check(!section.contains("requestReadAccess")
              && section.contains(".onChange(of:rideMaps.accessRevision){_inTask{awaituploads.refreshRides()}}")
              && section.contains("tryawaituploads.requestHealthAccess()guardtarget==uploads.connection.authorizationID,uploads.setAutomatic(true)else"),
              "The list follows it, and Turn On keeps its own consent")
        let app = try source("BikeComputerApp.swift")
        check(app.contains("upload.service.onHealthAccess={[weakrideMaps]inrideMaps?.accessChanged()}"),
              "Missing maps get another look after it")
        check(app.contains("UIApplication.didEnterBackgroundNotification).sink{[rideMaps]_inMainActor.assumeIsolated{rideMaps.clear()}}"),
              "The background empties the store")
        for path in ["Models/RideMapStore.swift", "Models/RideMapDetail.swift", "Models/RideMapPreview.swift", "Views/RideMapViews.swift"] {
            let text = try source(path)
            check(!text.contains("FileManager") && !text.contains("UserDefaults") && !text.contains("SavedRoutePhotos.store.")
                  && !text.contains("PhoneRouteLibrary") && !text.contains("DiskCache"),
                  "\(path) keeps ride maps out of files and the route library")
        }
    }
}
