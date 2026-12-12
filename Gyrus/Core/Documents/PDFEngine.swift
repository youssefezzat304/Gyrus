import Foundation

nonisolated enum PDFEngine {
    enum Deferred: Error { case memoryPressure }

    enum Lane {
        case interactive, maintenance, migration

        private static let interactiveQueue = DispatchQueue(label: "Gyrus.pdf.interactive", qos: .userInitiated, autoreleaseFrequency: .workItem)
        private static let maintenanceQueue = DispatchQueue(label: "Gyrus.pdf.maintenance", qos: .utility, autoreleaseFrequency: .workItem)
        private static let migrationQueue = DispatchQueue(label: "Gyrus.pdf.migration", qos: .utility, autoreleaseFrequency: .workItem)

        var queue: DispatchQueue {
            switch self {
            case .interactive: Self.interactiveQueue
            case .maintenance: Self.maintenanceQueue
            case .migration: Self.migrationQueue
            }
        }
    }

    static func run<Value: Sendable>(_ lane: Lane, _ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let admission = Admission()
        let queueWait = HistoryInstrumentation.begin("PDFQueueWait")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lane.queue.async {
                    HistoryInstrumentation.end("PDFQueueWait", queueWait)
                    if admission.cancelled { continuation.resume(throwing: CancellationError()) }
                    else if case .maintenance = lane, ResourceGovernor.shared.defersMaintenance {
                        continuation.resume(throwing: Deferred.memoryPressure)
                    }
                    else { continuation.resume(with: Result(catching: work)) }
                }
            }
        } onCancel: { admission.cancel() }
    }

    private final class Admission: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var cancelled: Bool { lock.withLock { value } }
        func cancel() { lock.withLock { value = true } }
        }
}

private nonisolated final class ResourceGovernor: @unchecked Sendable {
    static let shared = ResourceGovernor()
    private let lock = NSLock()
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
        queue: DispatchQueue(label: "Gyrus.memory-pressure", qos: .utility))
    private var pressured = false

    private init() {
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            let events = self.pressure.data
            self.lock.withLock { self.pressured = events.contains(.warning) || events.contains(.critical) }
        }
        pressure.activate()
    }

    var defersMaintenance: Bool { lock.withLock { pressured } }
}
