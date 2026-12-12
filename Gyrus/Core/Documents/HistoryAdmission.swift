import Foundation

/// A session owns its reservation until SQLite acknowledges the edit or the session is released.
nonisolated final class HistoryAdmission: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var total = 0
    private static let maximum = 256 * 1024 * 1024
    private var held = 0

    func reserve(_ bytes: Int) -> Bool {
        Self.lock.withLock {
            guard bytes >= 0, bytes <= Self.maximum - Self.total else { return false }
            held += bytes
            Self.total += bytes
            return true
        }
    }

    func release(_ bytes: Int) {
        Self.lock.withLock {
            held -= bytes
            Self.total -= bytes
        }
    }

    deinit { Self.lock.withLock { Self.total -= held } }
}
