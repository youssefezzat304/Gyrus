import Foundation

nonisolated enum HistoryEngine {
    struct Transition {
        let operations: [HistoryOperation]
        let reverse: Bool
    }

    static func transition(in history: DocumentHistory, to position: Int) throws -> Transition {
        guard (0...history.entries.count).contains(position), (0...history.entries.count).contains(history.cursor) else {
            throw HistoryFailure.invalid
        }
        let reverse = position < history.cursor
        let range = history.entries[min(position, history.cursor)..<max(position, history.cursor)]
        let ordered = reverse ? Array(range.reversed()) : Array(range)
        let operations = try ordered.map { entry in
            guard let operation = entry.operation else { throw HistoryFailure.invalid }
            return operation
        }
        return Transition(operations: operations, reverse: reverse)
    }

    static func accept(_ entry: HistoryAction, in history: inout DocumentHistory, replacingFuture: Bool) {
        if replacingFuture {
            history.entries.removeSubrange(history.cursor...)
            history.checkpointData = nil
            history.checkpointState = nil
        }
        history.entries.append(entry)
        history.cursor += 1
        history.lastSequence = entry.sequence
    }
}
