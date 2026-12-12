import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RecoveryWindowGuard: NSViewRepresentable {
    let documents: [OpenedDocument]
    let select: (OpenedDocument) -> Void
    func makeCoordinator() -> Guard { Guard() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            coordinator.documents = documents
            if window.delegate !== coordinator {
                coordinator.original = window.delegate
                window.delegate = coordinator
            }
            RecoveryLifecycle.windows[ObjectIdentifier(window)] = (window, documents, select)
        }
    }
    final class Guard: NSObject, NSWindowDelegate {
        weak var original: NSWindowDelegate?
        var documents: [OpenedDocument] = []
        var closing: Task<Void, Never>?
        var allowsClose = false
        var activity: UUID?
        override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || original?.responds(to: selector) == true }
        override func forwardingTarget(for selector: Selector!) -> Any? { original }
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if allowsClose { return original?.windowShouldClose?(sender) ?? true }
            guard closing == nil else { return false }
            activity = BackgroundActivityRegistry.shared.begin("Finishing saves", document: documents.first?.id ?? UUID(), priority: 4, cancel: { [weak self] in
                self?.closing?.cancel()
                if let activity = self?.activity { BackgroundActivityRegistry.shared.end(activity) }
            })
            closing = Task { @MainActor [weak self, weak sender] in
                guard let self else { return }
                defer {
                    if let activity { BackgroundActivityRegistry.shared.end(activity) }
                    closing = nil
                }
                if await RecoveryLifecycle.protect(documents, cancel: { [weak self] in
                    self?.closing?.cancel()
                    if let activity = self?.activity { BackgroundActivityRegistry.shared.end(activity) }
                }), !Task.isCancelled, let sender {
                    allowsClose = true
                    sender.performClose(nil)
                }
            }
            return false
        }
        func windowWillClose(_ notification: Notification) {
            if let window = notification.object as? NSWindow { RecoveryLifecycle.windows.removeValue(forKey: ObjectIdentifier(window)) }
            original?.windowWillClose?(notification)
        }
    }
}
final class RecoveryLifecycle: NSObject, NSApplicationDelegate {
    static var windows: [ObjectIdentifier: (NSWindow, [OpenedDocument], (OpenedDocument) -> Void)] = [:]
    static func existingWindow(for url: URL) -> NSWindow? {
        for (window, documents, select) in windows.values {
            if let document = documents.first(where: { ImageDocumentIO.sameFile($0.recentFile.url, url) || ImageDocumentIO.sameFile($0.sourceImageURL, url) }) {
                select(document)
                return window
            }
        }
        return nil
    }
    static func protect(_ documents: [OpenedDocument], cancel: (() -> Void)? = nil) async -> Bool {
        var discarded: [OpenedDocument] = []
        for document in documents {
            await document.waitForHistory()
            if Task.isCancelled { return false }
            let restriction = document.beginClosing()
            defer { document.endClosing(restriction) }
            if document.hasSaveableChanges || document.hasUnsubmittedComment {
                let alert = NSAlert()
                alert.messageText = "Save changes to “\(document.filename)”?"
                alert.informativeText = "Discarded work stays in Recovery Trash for 7 days."
                alert.addButton(withTitle: "Save")
                alert.addButton(withTitle: "Discard Changes")
                alert.addButton(withTitle: "Cancel")
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    let saving = BackgroundActivityRegistry.shared.begin("Finishing saves", document: document.id, blocksEditing: true, priority: 4, cancel: cancel)
                    defer { BackgroundActivityRegistry.shared.end(saving) }
                    do {
                        try await withTaskCancellationHandler {
                        if document.needsImageSaveLocation || document.requiresRecoverySaveAs {
                            let panel = NSSavePanel()
                            panel.allowedContentTypes = document.capabilities.isImage ? [ImageDocumentIO.packageType] : [.pdf]
                            panel.nameFieldStringValue = document.capabilities.isImage ? "Recovered.gyrusimage" : document.filename
                            guard panel.runModal() == .OK, let url = panel.url else { throw CancellationError() }
                            try await document.writeAsync(to: url)
                            document.requiresRecoverySaveAs = false
                        } else { try await document.saveAsync() }
                        } onCancel: { Task { @MainActor in BackgroundActivityRegistry.shared.end(saving) } }
                    } catch is CancellationError { return false }
                    catch { document.recoveryError = error.localizedDescription; return false }
                case .alertSecondButtonReturn:
                    discarded.append(document)
                    continue
                default: return false
                }
            }
            if Task.isCancelled { return false }
            let activity = BackgroundActivityRegistry.shared.begin("Finishing saves", document: document.id, blocksEditing: true, priority: 4, cancel: cancel)
            do {
                try await withTaskCancellationHandler {
                    try await document.prepareToClose()
                } onCancel: {
                    Task { @MainActor in BackgroundActivityRegistry.shared.end(activity) }
                }
            } catch is CancellationError { BackgroundActivityRegistry.shared.end(activity); return false }
            catch { document.recoveryError = error.localizedDescription; BackgroundActivityRegistry.shared.end(activity); return false }
            BackgroundActivityRegistry.shared.end(activity)
        }
        if Task.isCancelled { return false }
        for document in discarded {
            do { try await document.discardRecoveryAsync() } catch { document.recoveryError = error.localizedDescription; return false }
        }
        return true
    }
    private var terminationTask: Task<Void, Never>?
    private var terminationActivity: UUID?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationTask == nil else { return .terminateLater }
        let documents = Self.windows.values.flatMap { $0.1 }
        terminationActivity = BackgroundActivityRegistry.shared.begin("Finishing saves", document: documents.first?.id ?? UUID(), priority: 4, cancel: { [weak self] in
            self?.terminationTask?.cancel()
            if let activity = self?.terminationActivity { BackgroundActivityRegistry.shared.end(activity) }
        })
        terminationTask = Task { @MainActor [self] in
            let ready = await Self.protect(documents, cancel: { [weak self] in
                self?.terminationTask?.cancel()
                if let activity = self?.terminationActivity { BackgroundActivityRegistry.shared.end(activity) }
            })
            if let terminationActivity { BackgroundActivityRegistry.shared.end(terminationActivity) }
            terminationTask = nil
            sender.reply(toApplicationShouldTerminate: ready && !Task.isCancelled)
        }
        return .terminateLater
    }
}
