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

    func noteBicinoConnected(firmwareTarget: String) {
        guard !strava.disconnectPending else { return }
        service.noteBicinoConnected(firmwareTarget: firmwareTarget)
    }

    func activate(look: Bool = false) {
        service.reloadIfLocked()
        let needed = service.hasWork && !strava.disconnectPending
        observe(needed)
        guard needed || (look && service.connection.connected && !strava.disconnectPending) else {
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
            while wantsPass && !Task.isCancelled {
                let look = wantsLook
                wantsPass = false
                wantsLook = false
                guard !isRecordingRide(), !strava.disconnectPending, strava.activity != .authorizing else { break }
                await service.runPass(look: look)
            }
            work = nil
            finish(success: !Task.isCancelled && service.lastBlocker != .storage)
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
        if needed && registered {
            let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
            request.earliestBeginDate = Date().addingTimeInterval(service.hasOutstandingRides ? 900 : 3600)
            do {
                try BGTaskScheduler.shared.submit(request)
                service.refreshUnavailable = false
            }
            catch { service.refreshUnavailable = true }
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
        }
        if needed && service.hasOutstandingRides && UIApplication.shared.applicationState == .active {
            nextTry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                self?.activate()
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
