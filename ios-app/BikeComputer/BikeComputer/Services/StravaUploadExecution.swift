import Foundation

nonisolated enum StravaUploadExecution {
    /// How soon a pass that left something open runs again while the app is
    /// in use.
    static let foregroundRetrySeconds: TimeInterval = 90

    /// Whether a file may start leaving. Only files ask: a report or a ride
    /// state fits in any wake.
    static func canStart(recording: Bool, active: Bool, backgroundSeconds: TimeInterval) -> Bool {
        !recording && (active || backgroundSeconds >= 20)
    }

    /// Whether a pass did what it could in its wake, for the system's
    /// background task. A file left for a longer wake is no failure: its
    /// reports and states went through.
    static func didItsWork(_ blocker: StravaRideUploadBlocker?) -> Bool {
        switch blocker {
        case nil, .notNow, .uploadPaused, .notConnected: true
        case .waiting, .storage, .phoneLocked, .connectionChanged: false
        }
    }

    /// Whether what stopped a pass contradicts the connection as last read,
    /// so that it is read once more before anything else goes out.
    static func readsConnectionAgain(
        after blocker: StravaRideUploadBlocker?, connection: StravaRideUploadConnection
    ) -> Bool {
        switch blocker {
        case .connectionChanged: true
        case .notConnected: connection.connected
        case .uploadPaused: connection.uploadAvailable
        case nil, .waiting, .storage, .phoneLocked, .notNow: false
        }
    }

    /// How long until the next pass nobody asks for: the usual pace, if any,
    /// or sooner when an early empty ride can be read again. While that
    /// ride's window is open and it still could not be read, it is tried at
    /// the foreground pace until the window closes.
    static func nextPass(usual: TimeInterval?, recheck: Date?, now: Date) -> TimeInterval? {
        let early = recheck.map { $0 > now ? $0.timeIntervalSince(now) + 1 : foregroundRetrySeconds }
        return [usual, early].compactMap { $0 }.min()
    }
}

/// A queued Health delivery has its own deadline, even when another upload
/// is already in flight. Finishing, timing out and expiring may race.
@MainActor
final class StravaHealthWakeAnswers {
    private var callbacks = [UUID: () -> Void]()

    func enqueue(_ callback: @escaping () -> Void) -> UUID {
        let id = UUID()
        callbacks[id] = callback
        return id
    }

    func complete(_ id: UUID) { callbacks.removeValue(forKey: id)?() }

    func completeAll() {
        let pending = callbacks
        callbacks.removeAll()
        pending.values.forEach { $0() }
    }
}
