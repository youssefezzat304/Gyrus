import PDFKit

final class TransactionEngine {
    let adapter = PDFKitAdapter()
    private(set) var blocked = false
    private(set) var failedTransactionID: UUID?
    private var rollbackResources: [PDFKitAdapter.Prepared] = []
    var fault: ((String) throws -> Void)?
    var rollbackFault: ((String) throws -> Void)?

    func execute(_ steps: [(HistoryEntry<PDFTransaction>, Bool)], on document: PDFDocument,
                 supplied: [UUID: PDFAnnotation] = [:]) throws {
        guard !blocked else { throw TransactionFailure.rollback }
        failedTransactionID = nil
        var applied: [PDFKitAdapter.Prepared] = []
        var executionBytes = 0
        do {
            for (entry, reverse) in steps {
                failedTransactionID = entry.id
                let prepared = try adapter.prepare(entry.payload, reverse: reverse, document: document, supplied: supplied)
                executionBytes += prepared.pages.reduce(0) { $0 + ($1.before.count + $1.after.count) * MemoryLayout<PDFAnnotation>.stride }
                    + prepared.rotations.count * 64 + prepared.comments.reduce(0) { $0 + ($1.before?.utf8.count ?? 0) + ($1.after?.utf8.count ?? 0) }
                guard executionBytes <= DocumentSessions.shared.executionHeadroom else { throw TransactionFailure.memory }
                applied.append(prepared)
                if applied.count == 1 || applied.count % 64 == 0 { DocumentSessions.shared.recordExecution(executionBytes) }
                try prepared.apply(reverse: false, fault: fault)
            }
            DocumentSessions.shared.recordExecution(executionBytes)
            failedTransactionID = nil
        } catch {
            do {
                for prepared in applied.reversed() { try prepared.apply(reverse: true, fault: rollbackFault) }
            } catch {
                blocked = true
                rollbackResources = applied
                throw TransactionFailure.rollback
            }
            throw error
        }
    }

    func retryRollback() throws {
        guard blocked else { return }
        for prepared in rollbackResources.reversed() { try prepared.apply(reverse: true) }
        rollbackResources.removeAll()
        blocked = false
    }

    func reset() {
        blocked = false
        failedTransactionID = nil
        rollbackResources.removeAll()
        adapter.reset()
    }
}
