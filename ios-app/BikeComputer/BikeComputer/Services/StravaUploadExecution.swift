import Foundation

nonisolated enum StravaUploadExecution {
    static func canStart(recording: Bool, active: Bool, backgroundSeconds: TimeInterval) -> Bool {
        !recording && (active || backgroundSeconds >= 20)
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
