import SwiftUI

@Observable
@MainActor final class BackgroundActivityRegistry {
    enum Kind: Int {
        case maintenance, persistence, foreground, lifecycle
        init(label: String) {
            switch label {
            case "Saving history", "Saving comments", "Saving draft": self = .persistence
            case "Finishing saves", "Waiting for storage": self = .lifecycle
            case "Saving document", "Restoring document", "Restoring history", "Converting history", "Refreshing PDFs", "Opening document", "Restoring session", "Exporting document": self = .foreground
            default: self = .maintenance
            }
        }
    }
    struct Activity {
        let document: UUID
        let label: String
        let filename: String?
        let kind: Kind
        func displayLabel(for selected: UUID?) -> String {
            guard document != selected, let filename else { return label }
            return label + ": " + filename
        }
        let blocksEditing: Bool
        let priority: Int
        let started: UInt64
        var cancel: (() -> Void)? = nil
    }
    static let shared = BackgroundActivityRegistry()
    private var activities: [UUID: Activity] = [:]
    @ObservationIgnored private var cancelReadiness: [UUID: Task<Void, Never>] = [:]
    private var filenames: [UUID: String] = [:]
    func name(document: UUID, filename: String) { filenames[document] = filename }
    private let now: () -> UInt64
    private let sleep: @Sendable (UInt64) async -> Void
    init(now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }) {
        self.now = now; self.sleep = sleep
    }
    func begin(_ label: String, document: UUID, blocksEditing: Bool = false, priority: Int = 0, cancel: (() -> Void)? = nil) -> UUID {
        let token = UUID()
        activities[token] = Activity(document: document, label: label, filename: filenames[document], kind: Kind(label: label), blocksEditing: blocksEditing, priority: priority, started: now())
        if let cancel {
            cancelReadiness[token] = Task { @MainActor in
                await sleep(250_000_000)
                if activities[token] != nil { activities[token]?.cancel = cancel }
                cancelReadiness.removeValue(forKey: token)
            }
        }
        return token
    }
    func waitUntilCancellable(_ token: UUID) async { await cancelReadiness[token]?.value }
    @discardableResult
    func end(_ token: UUID) -> Task<Void, Never>? {
        guard let activity = activities[token] else { return nil }
        // Editing restrictions end immediately; the visual indicator has a short minimum lifetime.
        activities[token] = Activity(document: activity.document, label: activity.label, filename: activity.filename, kind: activity.kind, blocksEditing: false, priority: activity.priority, started: activity.started)
        let elapsed = now() >= activity.started ? now() - activity.started : 0
        return Task { @MainActor in
            if elapsed < 150_000_000 { await sleep(150_000_000 - elapsed) }
            self.activities.removeValue(forKey: token)
        }
    }
    func activity(for document: UUID?) -> Activity? {
        activities.values.min {
            if $0.blocksEditing != $1.blocksEditing { return $0.blocksEditing }
            if $0.kind != $1.kind { return $0.kind.rawValue > $1.kind.rawValue }
            if ($0.document == document) != ($1.document == document) { return $0.document == document }
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.started < $1.started
        }
    }
    func blocksEditing(_ document: UUID) -> Bool { activities.values.contains { $0.document == document && $0.blocksEditing } }
}

/// Changes of activity kind are announced; revisions sharing the same visible label are silent.
@MainActor func announceBackgroundActivity(_ status: String?) {
    guard let status, NSWorkspace.shared.isVoiceOverEnabled else { return }
    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
        userInfo: [.announcement: status, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
}
