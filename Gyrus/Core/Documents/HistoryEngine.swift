import Foundation

/// Revision identities remain meaningful even when the corresponding timeline entry is removed.
struct HistoryEntry<Payload>: Identifiable {
    let id = UUID()
    let revisionID = UUID()
    let title: String
    let timestamp = Date()
    let pages: [Int]
    let payload: Payload
    let retainedBytes: Int
}

struct HistoryEngine<Payload> {
    private(set) var baselineID = UUID()
    private(set) var baselineDate = Date()
    private(set) var entries: [HistoryEntry<Payload>] = []
    private(set) var cursor = 0
    private(set) var invalidTransactions: Set<UUID> = []

    var currentRevisionID: UUID { revision(at: cursor) }
    var hasFuture: Bool { cursor < entries.count }
    private(set) var retainedBytes = 0
    var futureBytes: Int { entries.dropFirst(cursor).reduce(0) { $0 + $1.retainedBytes } }
    var canUndo: Bool { canRestore(to: cursor - 1) }
    var canRedo: Bool { canRestore(to: cursor + 1) }

    func revision(at position: Int) -> UUID {
        position == 0 ? baselineID : entries[position - 1].revisionID
    }

    func position(of revision: UUID) -> Int? {
        if revision == baselineID { return 0 }
        return entries.firstIndex { $0.revisionID == revision }.map { $0 + 1 }
    }

    func canRestore(to position: Int) -> Bool {
        guard position != cursor, (0...entries.count).contains(position) else { return false }
        let range = min(cursor, position)..<max(cursor, position)
        return entries[range].allSatisfy { !invalidTransactions.contains($0.id) }
    }

    func transition(to position: Int) -> [(entry: HistoryEntry<Payload>, reverse: Bool)] {
        guard canRestore(to: position) else { return [] }
        if position < cursor { return entries[position..<cursor].reversed().map { ($0, true) } }
        return entries[cursor..<position].map { ($0, false) }
    }

    mutating func commit(_ entry: HistoryEntry<Payload>, replacingLast: Bool = false) {
        if replacingLast {
            precondition(!hasFuture && canUndo)
            retainedBytes -= entries.removeLast().retainedBytes
            cursor -= 1
        }
        retainedBytes -= futureBytes
        retainedBytes += entry.retainedBytes
        invalidTransactions.subtract(entries.dropFirst(cursor).map(\.id))
        entries.removeSubrange(cursor..<entries.count)
        entries.append(entry)
        cursor = entries.count
    }

    mutating func finishRestoration(to position: Int) { cursor = position }
    mutating func invalidate(_ transaction: UUID) { invalidTransactions.insert(transaction) }

    mutating func clear() {
        baselineID = currentRevisionID
        baselineDate = Date()
        entries.removeAll()
        retainedBytes = 0
        invalidTransactions.removeAll()
        cursor = 0
    }
}
