import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DocumentWindowGuard: NSViewRepresentable {
    let documents: [OpenedDocument]
    let select: (OpenedDocument) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async { [weak coordinator] in
            guard let window = view.window, let coordinator else { return }
            coordinator.documents = documents
            coordinator.select = select
            coordinator.window = window
            if window.delegate !== coordinator {
                coordinator.original = window.delegate
                window.delegate = coordinator
            }
            for tab in documents {
                DocumentSessions.shared.register(tab) { [weak coordinator, weak tab] in
                    guard let coordinator, let tab else { return }
                    coordinator.select?(tab)
                    coordinator.window?.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSWindowDelegate {
        weak var original: NSWindowDelegate?
        weak var window: NSWindow?
        var select: ((OpenedDocument) -> Void)?
        var documents: [OpenedDocument] = []
        var closing = false
        var permitsClose = false
        override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || original?.responds(to: selector) == true }
        override func forwardingTarget(for selector: Selector!) -> Any? { original }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if permitsClose || DocumentLifecycle.terminating { return original?.windowShouldClose?(sender) ?? true }
            guard !closing, !DocumentLifecycle.terminationPending else { return false }
            closing = true
            Task { @MainActor [weak self, weak sender] in
                guard let self else { return }
                defer { closing = false; permitsClose = false }
                if await DocumentLifecycle.confirmClose(documents) {
                    permitsClose = true
                    sender?.performClose(nil)
                }
            }
            return false
        }

        func windowWillClose(_ notification: Notification) {
            for tab in documents { DocumentSessions.shared.remove(tab) }
            documents.removeAll()
            select = nil
            original?.windowWillClose?(notification)
        }
    }
}

final class DocumentLifecycle: NSObject, NSApplicationDelegate {
    static var terminating = false
    static var terminationPending = false

    static func confirmClose(_ documents: [OpenedDocument]) async -> Bool {
        // A different document can still be edited while a save is writing in the background.
        // Remember each approved state and revalidate it before closing the window/application.
        struct Approval {
            let document: OpenedDocument
            let revision: UUID
            let text: String
            let comment: String
            let drawing: PDFDrawing?
            let commentID: UUID?
            let discarded: Bool
        }
        var approved: [Approval] = []
        func approve(_ document: OpenedDocument, discarded: Bool) {
            approved.append(.init(document: document, revision: document.currentRevisionID,
                                  text: document.workspace.drawing.textDraft, comment: document.workspace.commentDraft,
                                  drawing: document.workspace.drawing.textEdit?.drawing, commentID: document.workspace.comment?.id,
                                  discarded: discarded))
        }
        for document in documents {
            guard !document.operationInProgress else { return false }
            guard document.hasChanges || document.integrityBlocked || document.pendingSave != nil else { approve(document, discarded: false); continue }
            let alert = NSAlert()
            alert.messageText = "Save changes to “\(document.filename)”?"
            if document.integrityBlocked { alert.informativeText = "The working document could not be verified. Reload or discard the changes." }
            if document.pendingSave != nil { alert.informativeText = "The last file write could not be verified." }
            let saveButton = alert.addButton(withTitle: document.pendingSave == nil ? "Save" : "Save As…")
            saveButton.isEnabled = !document.integrityBlocked
            alert.addButton(withTitle: "Discard Changes")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                do {
                    if document.needsImageSaveLocation || document.pendingSave != nil {
                        let panel = NSSavePanel()
                        panel.allowedContentTypes = document.capabilities.isImage ? [ImageDocumentIO.packageType] : [.pdf]
                        panel.nameFieldStringValue = document.filename
                        guard panel.runModal() == .OK, let url = panel.url else { return false }
                        try await document.writeAsync(to: url)
                    } else { try await document.saveAsync() }
                    approve(document, discarded: false)
                } catch {
                    let failure = NSAlert(error: error)
                    failure.runModal()
                    return false
                }
            case .alertSecondButtonReturn: approve(document, discarded: true)
            default: return false
            }
        }
        return approved.allSatisfy { approval in
            let document = approval.document
            guard !document.operationInProgress, document.currentRevisionID == approval.revision else { return false }
            if !approval.discarded { return !document.hasChanges && !document.integrityBlocked && document.pendingSave == nil }
            return document.workspace.drawing.textDraft == approval.text && document.workspace.commentDraft == approval.comment &&
                document.workspace.drawing.textEdit?.drawing == approval.drawing && document.workspace.comment?.id == approval.commentID
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.terminationPending else { return .terminateLater }
        Self.terminationPending = true
        Task { @MainActor in
            let allowed = await Self.confirmClose(DocumentSessions.shared.openDocuments)
            Self.terminationPending = false
            Self.terminating = allowed
            sender.reply(toApplicationShouldTerminate: allowed)
        }
        return .terminateLater
    }
}
