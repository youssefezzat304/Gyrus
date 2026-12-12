import Foundation

/// Every Gyrus writer for a destination uses the same lock and ownership record.
/// Locks are taken only on utility workers, never while handling input.
nonisolated enum SourceWriteCoordinator {
    private static let registry = NSLock()
    nonisolated(unsafe) private static var locks: [String: NSRecursiveLock] = [:]
    nonisolated(unsafe) private static var written: [String: String] = [:]
    private static func key(_ url: URL) -> String {
        let destination = url.lastPathComponent == "annotations.pdf" && url.deletingLastPathComponent().pathExtension == "gyrusimage" ? url.deletingLastPathComponent() : url
        return destination.standardizedFileURL.resolvingSymlinksInPath().path
    }
    static func withAccess<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        let key = key(url)
        registry.lock()
        let lock = locks[key] ?? NSRecursiveLock()
        locks[key] = lock
        registry.unlock()
        lock.lock(); defer { lock.unlock() }
        return try body()
    }
    static func accepts(_ actual: Data, expected: Data, at url: URL) -> Bool {
        registry.lock(); let previous = written[key(url)]; registry.unlock()
        return actual == expected || previous.map { ImageDocumentIO.digest(actual) == $0 } == true
    }
    static func latest(at url: URL) -> Data? {
        let destination = key(url)
        registry.lock(); let expected = written[destination]; registry.unlock()
        guard let expected, let data = try? Data(contentsOf: url), ImageDocumentIO.digest(data) == expected else { return nil }
        return data
    }
    static func didWrite(_ data: Data, to url: URL, digest: String? = nil) {
        let destination = key(url)
        let digest = digest ?? ImageDocumentIO.digest(data)
        registry.lock(); written[destination] = digest; registry.unlock()
    }
}
