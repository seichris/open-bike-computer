import BackgroundTasks
import HealthKit
import UIKit

/// A single, serialized drain for Health deliveries, refresh tasks, foreground
/// retries and user actions. No Health completion depends on network latency.
@MainActor
final class StravaRideUploadCoordinator {
    let service: StravaRideUploadService
    private let strava: StravaIntegrationCoordinator
    private let observer: StravaRideHealthObserver
    private let isRecordingRide: () -> Bool
    private var observing: Bool?
    private var deliveryChange: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var nextTry: Task<Void, Never>?
    private var wantsPass = false
    private var wantsLook = false
    /// The rider opened Rides and the server has not answered since.
    private var lookUnanswered = false
    private var time = UIBackgroundTaskIdentifier.invalid
    private let answers = StravaHealthWakeAnswers()
    private var refresh: BGAppRefreshTask?
    private var registered = false
    private static let identifier = (Bundle.main.bundleIdentifier ?? "") + ".strava-refresh"

    init(strava: StravaIntegrationCoordinator, client: StravaIntegrationClient,
         healthStore: HKHealthStore, isRecordingRide: @escaping () -> Bool) {
        self.strava = strava
        self.observer = StravaRideHealthObserver(healthStore: healthStore)
        self.isRecordingRide = isRecordingRide
        service = StravaRideUploadService(client: client, healthStore: healthStore,
                                         appBundleID: Bundle.main.bundleIdentifier ?? "")
        strava.rideUpload = service
        service.onRequest = { [weak self] look in self?.activate(look: look) }
        service.onStatus = { [weak strava] status in strava?.adopt(status) }
        service.onDisconnect = { [weak self] in self?.stop() }
        service.mayStartFile = { [weak self] in self?.canStart == true }
    }

    private var canStart: Bool {
        let app = UIApplication.shared
        return !strava.disconnectPending && strava.activity != .authorizing &&
            StravaUploadExecution.canStart(recording: isRecordingRide(), active: app.applicationState == .active,
                                           backgroundSeconds: time == .invalid ? 0 : app.backgroundTimeRemaining)
    }

    func launch() {
        guard StravaOAuthPurposeV1.uploadsEnabled else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) {
            [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let refresh = task as? BGAppRefreshTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.refresh = refresh
                refresh.expirationHandler = { [weak self] in
                    Task { @MainActor in self?.expire() }
                }
                self.activate()
            }
        }
        activate()
    }

    func activate(look: Bool = false) {
        guard StravaOAuthPurposeV1.uploadsEnabled else { return }
        service.reloadIfLocked()
        let needed = service.hasWork && !strava.disconnectPending
        observe(needed)
        // Opening Rides asks the server even when nothing is known yet, as
        // after a start without a network.
        guard needed || (look && strava.isConfigured && !strava.disconnectPending) else {
            if work == nil { finish(success: true) }
            return
        }
        wantsPass = true
        wantsLook = wantsLook || look
        guard work == nil else { return }
        nextTry?.cancel()
        time = UIApplication.shared.beginBackgroundTask(withName: "Strava ride upload") { [weak self] in
            self?.expire()
        }
        work = Task { [weak self] in
            guard let self else { return }
            var didItsWork = false
            while wantsPass && !Task.isCancelled {
                let look = wantsLook
                wantsPass = false
                wantsLook = false
                guard !isRecordingRide(), !strava.disconnectPending, strava.activity != .authorizing else { break }
                let blocker = await service.runPass(look: look)
                didItsWork = StravaUploadExecution.didItsWork(blocker)
                lookUnanswered = (look || lookUnanswered) && blocker == .waiting && !Task.isCancelled
            }
            work = nil
            finish(success: !Task.isCancelled && didItsWork)
            if wantsPass { activate(look: wantsLook) }
        }
    }

    private func observe(_ on: Bool) {
        guard observing != on else { return }
        let wasObserving = observing
        observing = on
        if on {
            observer.start { [weak self] answer in
                guard let self else { answer(); return }
                let id = answers.enqueue(answer)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(12))
                    self?.answers.complete(id)
                }
                activate()
            }
        } else {
            observer.stop()
        }
        guard on || wasObserving == true else { return }
        let previous = deliveryChange
        deliveryChange = Task { [weak self, observer] in
            await previous?.value
            let success = await observer.setBackgroundDelivery(on)
            guard let self, observing == on else { return }
            service.deliveryUnavailable = on && !success
        }
    }

    private func stop() {
        observe(false)
        nextTry?.cancel()
        lookUnanswered = false
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
        expire()
    }

    private func expire() {
        work?.cancel()
        wantsPass = false
        wantsLook = false
        finish(success: false)
    }

    private func finish(success: Bool) {
        answers.completeAll()
        let needed = service.hasWork && !strava.disconnectPending
        observe(needed)
        nextTry?.cancel()
        if needed && !registered { service.refreshUnavailable = true }
        let now = Date()
        let recheck = needed ? service.nextRecheck : nil
        if needed && registered {
            let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
            request.earliestBeginDate = StravaUploadExecution.nextPass(
                usual: service.hasOutstandingRides ? 900 : 3600, recheck: recheck, now: now
            ).map(now.addingTimeInterval)
            do {
                try BGTaskScheduler.shared.submit(request)
                service.refreshUnavailable = false
            }
            catch { service.refreshUnavailable = true }
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
        }
        let unfinished = (needed && service.hasOutstandingRides) || lookUnanswered
        if UIApplication.shared.applicationState == .active, let delay = StravaUploadExecution.nextPass(
            usual: unfinished ? StravaUploadExecution.foregroundRetrySeconds : nil, recheck: recheck, now: now
        ) {
            let look = lookUnanswered
            nextTry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.activate(look: look)
            }
        }
        refresh?.setTaskCompleted(success: success)
        refresh = nil
        if time != .invalid {
            UIApplication.shared.endBackgroundTask(time)
            time = .invalid
        }
    }
}
