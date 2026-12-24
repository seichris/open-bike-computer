import Foundation

/// The one copy of the upload record in memory, and the only way to change
/// it or its file.
///
/// A pass works on its own copy between network calls and stores it after
/// every change. Each time it stores its copy, the rider's actions taken
/// since its last store are applied to that copy first, so the file always
/// holds both: a rider's action never writes over a send the pass marked,
/// and a pass never writes over a rider's action. An action is applied to
/// the latest stored record at once, so its result is what will happen.
/// Storing a pass's copy and clearing the record are each one step under
/// the lock, so a pass cannot bring a cleared record back.
nonisolated final class StravaRideUploadRecordKeeper: @unchecked Sendable {
    typealias Action = @Sendable (inout StravaRideUploadStoredState) -> Void

    private let lock = NSLock()
    private let store: StravaRideUploadStore
    private var current = StravaRideUploadStoredState()
    /// Changes when the record is cleared.
    private var generation = 0
    private var writeFailed = false
    var hasStorageError: Bool { locked { writeFailed } }
    /// The rider's actions not yet in the running pass's copy; nil while no
    /// pass runs.
    private var actionsForPass: [Action]?
    private var onChange: @Sendable () -> Void = {}

    init(store: StravaRideUploadStore) {
        self.store = store
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// The record as last changed.
    var state: StravaRideUploadStoredState { locked { current } }

    /// Called after every change, from whichever thread made it.
    func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        locked { onChange = handler }
    }

    /// Reads the file. Throws while the phone has not been unlocked since it
    /// started. A send without a recorded outcome was cut off: it may have
    /// reached Strava, so it is reported as unclear.
    func load(now: Date) throws {
        var loaded = try store.load()
        loaded.ledger.recoverInterruptedSends(now: now)
        let changed: Bool = locked {
            // A running pass keeps the record it has.
            guard actionsForPass == nil else { return false }
            current = loaded
            return true
        }
        if changed { notify() }
    }

    /// Applies a change to the latest record, stores it, and returns what
    /// the change returned. A running pass gets the change with its next store.
    @discardableResult
    func mutate<Result>(_ action: @escaping @Sendable (inout StravaRideUploadStoredState) -> Result) -> Result {
        let result: Result = locked {
            var next = current
            let result = action(&next)
            do {
                try store.commit(&next, replacing: current.revision)
                current = next
                writeFailed = false
                actionsForPass?.append { _ = action(&$0) }
            } catch {
                writeFailed = true
            }
            return result
        }
        notify()
        return result
    }

    /// Removes the record and its file. A pass that is running stores
    /// nothing more.
    func clear() {
        locked {
            generation += 1
            current = StravaRideUploadStoredState()
            if actionsForPass != nil { actionsForPass = [] }
            do { try store.erase(); writeFailed = false } catch { writeFailed = true }
        }
        notify()
    }

    /// One pass: the reports still due first (whatever authorization their
    /// rides are bound to), then the rides' states, then every ride that may
    /// go one step on. Nil when another pass is running.
    func runPass(
        connection: StravaRideUploadConnection,
        look: Bool,
        environment base: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        guard let (start, generation) = beginPass() else { return nil }
        defer { endPass() }
        var working = start
        var environment = base
        environment.save = { [self] state in storePass(&state, generation: generation) }
        if let blocker = await StravaRideUploadRunner.deliverReports(
            &working, connection: connection, environment: environment
        ) {
            return blocker
        }
        if let blocker = await StravaRideUploadRunner.refreshStates(
            &working, connection: connection, look: look, environment: environment
        ) {
            return blocker
        }
        return await StravaRideUploadRunner.run(&working, connection: connection, environment: environment)
    }

    private func beginPass() -> (StravaRideUploadStoredState, Int)? {
        locked {
            guard actionsForPass == nil else { return nil }
            actionsForPass = []
            return (current, generation)
        }
    }

    private func endPass() {
        locked { actionsForPass = nil }
    }

    /// Stores a pass's copy, with the rider's actions since its last store
    /// applied to it first. Nothing is stored for a record cleared meanwhile.
    private func storePass(_ working: inout StravaRideUploadStoredState, generation: Int) -> Bool {
        let stored: Bool = locked {
            guard generation == self.generation else { return false }
            for action in actionsForPass ?? [] { action(&working) }
            do {
                try store.commit(&working, replacing: current.revision)
                actionsForPass = []
                writeFailed = false
            } catch {
                writeFailed = true
                return false
            }
            current = working
            return true
        }
        if stored { notify() }
        return stored
    }

    private func notify() {
        locked { onChange }()
    }
}
