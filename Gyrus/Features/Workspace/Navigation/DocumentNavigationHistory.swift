import Foundation

/// Session-local navigation among documents that are still open.
struct DocumentNavigationHistory {
    private var entries: [UUID] = []
    private var cursor = -1

    var current: UUID? { entries.indices.contains(cursor) ? entries[cursor] : nil }
    var canGoBack: Bool { cursor > 0 }
    var canGoForward: Bool { cursor >= 0 && cursor + 1 < entries.count }

    mutating func visit(_ id: UUID) {
        guard current != id else { return }
        entries.removeSubrange((cursor + 1)..<entries.count)
        entries.append(id)
        cursor = entries.count - 1
    }

    mutating func goBack() -> UUID? {
        guard canGoBack else { return nil }
        cursor -= 1
        return current
    }

    mutating func goForward() -> UUID? {
        guard canGoForward else { return nil }
        cursor += 1
        return current
    }

    mutating func retainOpenDocuments(_ openIDs: Set<UUID>) {
        var retained: [UUID] = []
        var position = -1
        for (index, id) in entries.enumerated() where openIDs.contains(id) {
            if retained.last != id { retained.append(id) }
            if index <= cursor { position = retained.count - 1 }
        }
        entries = retained
        cursor = retained.isEmpty ? -1 : max(0, position)
    }
}
