import AppKit

/// Weak session membership also provides application-wide History admission accounting.
final class DocumentSessions {
    static let shared = DocumentSessions()
    private final class Member {
        weak var document: OpenedDocument?
        var activate: (() -> Void)?
        init(_ document: OpenedDocument) { self.document = document }
    }
    private var members: [UUID: Member] = [:]
    private var protectedDestinations: [URL] = []
    private var reservations: [URL: UUID] = [:]

    func isProtected(_ url: URL) -> Bool { protectedDestinations.contains { sameFile($0, url) } }
    func protectDestination(_ url: URL) { if !isProtected(url) { protectedDestinations.append(url) } }
    func resolveDestination(_ url: URL) { protectedDestinations.removeAll { sameFile($0, url) } }
    func reserve(_ url: URL, for id: UUID) -> Bool {
        guard !reservations.contains(where: { sameFile($0.key, url) }) else { return false }
        reservations[url] = id
        return true
    }
    func release(_ url: URL, for id: UUID) { if reservations[url] == id { reservations.removeValue(forKey: url) } }
    func isReserved(_ url: URL) -> Bool { reservations.keys.contains { sameFile($0, url) } }

    func canPrepare(_ bytes: Int) -> Bool {
        maximumPendingBytes = max(maximumPendingBytes, bytes)
        peakRetainedBytes = max(peakRetainedBytes, openDocuments.reduce(0) { $0 + $1.history.retainedBytes })
        sampleProcessMemory()
        return bytes <= executionHeadroom && openDocuments.reduce(0, { $0 + $1.history.retainedBytes }) + bytes <= historyLimit + executionHeadroom
    }
    // Provisional limits until representative workloads can be benchmarked.
    var historyLimit = 256 * 1024 * 1024
    var executionHeadroom = 256 * 1024 * 1024
    private(set) var maximumPendingBytes = 0
    private(set) var maximumExecutionBytes = 0
    private(set) var peakRetainedBytes = 0
    private(set) var peakProcessBytes: UInt64 = 0

    func track(_ tab: OpenedDocument) {
        members = members.filter { $0.value.document != nil }
        members[tab.id] = Member(tab)
    }
    func register(_ tab: OpenedDocument, activate: @escaping () -> Void) {
        members[tab.id]?.activate = activate
    }
    func remove(_ tab: OpenedDocument) { members.removeValue(forKey: tab.id) }
    func activate(_ tab: OpenedDocument) { members[tab.id]?.activate?() }
    var openDocuments: [OpenedDocument] { members.values.compactMap { $0.document } }

    func existing(for url: URL, excluding id: UUID? = nil) -> OpenedDocument? {
        members.values.first { member in
            guard member.activate != nil, let tab = member.document, tab.id != id else { return false }
            return [tab.recentFile.url, tab.sourceImageURL, tab.imagePackageURL, tab.pendingSave?.request.destination].compactMap { $0 }.contains { sameFile($0, url) }
        }?.document
    }

    static func sameFile(_ first: URL, _ second: URL) -> Bool {
        if ImageDocumentIO.sameFile(first, second) { return true }
        let a = try? first.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let b = try? second.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        guard let a = a as? NSObject, let b = b as? NSObject else { return false }
        return a.isEqual(b)
    }

    private func sameFile(_ first: URL, _ second: URL) -> Bool { Self.sameFile(first, second) }

    func admit(_ bytes: Int, for tab: OpenedDocument) -> [OpenedDocument]? {
        let documents = openDocuments
        let retained = documents.reduce(0) { $0 + $1.history.retainedBytes }
        maximumPendingBytes = max(maximumPendingBytes, bytes)
        maximumExecutionBytes = max(maximumExecutionBytes, bytes * 2)
        peakRetainedBytes = max(peakRetainedBytes, retained)
        sampleProcessMemory()
        guard bytes <= historyLimit, bytes <= executionHeadroom / 2,
              retained + bytes * 2 <= historyLimit + executionHeadroom else {
            _ = tab.confirmAction("History memory limit reached", message: "This operation needs more temporary memory. Clear some History and try again.", button: "OK")
            return nil
        }
        guard retained - tab.history.futureBytes + bytes > historyLimit else { return [] }
        let eligible = documents.filter { !$0.history.entries.isEmpty && ($0.id == tab.id || $0.canModify) }
        let alert = NSAlert()
        alert.messageText = "History memory limit reached"
        alert.informativeText = "Choose document histories to clear if this edit succeeds."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        let buttons = eligible.map { document in
            let button = NSButton(checkboxWithTitle: document.filename, target: nil, action: nil)
            button.state = document.id == tab.id ? .on : .off
            stack.addArrangedSubview(button)
            return button
        }
        alert.accessoryView = stack
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let selected = zip(eligible, buttons).filter { $0.1.state == .on }.map(\.0)
        let remaining = retained - selected.reduce(0) { $0 + $1.history.retainedBytes }
            - (selected.contains { $0.id == tab.id } ? 0 : tab.history.futureBytes)
        guard remaining + bytes <= historyLimit, selected.allSatisfy({ $0.id == tab.id || $0.canModify }) else { return nil }
        return selected
    }

    func recordExecution(_ bytes: Int) {
        maximumExecutionBytes = max(maximumExecutionBytes, bytes)
        sampleProcessMemory()
    }

    func sampleProcessMemory() {
        peakRetainedBytes = max(peakRetainedBytes, openDocuments.reduce(0) { $0 + $1.history.retainedBytes })
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS { peakProcessBytes = max(peakProcessBytes, UInt64(info.resident_size_max)) }
    }
}
