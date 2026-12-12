import Foundation
import os

nonisolated enum HistoryInstrumentation {
    static let log = OSLog(subsystem: "com.youssef.superpdf", category: "Document history")
    #if DEBUG
    private static let lock = NSLock()
    nonisolated(unsafe) private static var observer: (@Sendable (String, Bool) -> Void)?
    static func observe(_ value: (@Sendable (String, Bool) -> Void)?) {
        lock.lock(); observer = value; lock.unlock()
    }
    #endif
    static func begin(_ name: StaticString) -> OSSignpostID {
        #if DEBUG
        lock.lock(); let notify = observer; lock.unlock()
        notify?(String(describing: name), Thread.isMainThread)
        #endif
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        return id
    }
    static func end(_ name: StaticString, _ id: OSSignpostID) {
        os_signpost(.end, log: log, name: name, signpostID: id)
    }
}
