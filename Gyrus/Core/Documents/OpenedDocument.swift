import PDFKit
import SwiftUI

@Observable
final class OpenedDocument: Identifiable {
    let id = UUID()
    var isPreview = false
    let workspace = WorkspaceRuntime()
    private(set) var document: PDFDocument
    let sourceImageURL: URL?
    private(set) var imagePayload: ImageDocumentIO.Payload?
    private(set) var imagePackageURL: URL?
    private var packageVersion: DestinationVersion?
    private(set) var pendingSave: UncertainSave?
    var canSave: Bool { canModify && hasChanges }
    var canSaveAs: Bool { !operationInProgress && !integrityBlocked }
    var capabilities: DocumentCapabilities { DocumentCapabilities(isImage: imagePayload != nil) }
    var needsImageSaveLocation: Bool { imagePayload != nil && imagePackageURL == nil }
    private(set) var searchIndex: PDFSearchIndex
    private(set) var recentFile: RecentDocument
    var readingState: PDFReadingState {
        didSet {
            if readingState != oldValue { readingState.store(for: recentFile.url) }
        }
    }
    private(set) var layoutRevision = 0
    private(set) var annotationRevision = 0
    private var savedData: Data
    private var savedVersion: FileVersion?
    @ObservationIgnored private var observedDiskVersion: DestinationVersion?
    private var deferredDiskVersion: DestinationVersion?
    var hasDeferredDiskRefresh: Bool {
        deferredDiskVersion != nil && (hasChanges || hasUnsubmittedComment)
    }
    @ObservationIgnored private var unlockPassword: String?
    private(set) var history = HistoryEngine<PDFTransaction>()
    private(set) var savedRevisionID = UUID()
    @ObservationIgnored let transactionEngine = TransactionEngine()
    private(set) var integrityBlocked = false
    private(set) var operationInProgress = false
    private(set) var historyError: String?
    var currentRevisionID: UUID { history.currentRevisionID }
    var canModify: Bool { !operationInProgress && !integrityBlocked && pendingSave == nil }
    var confirmTruncation: (() -> Bool)?
    var hasMeaningfulDrawingDraft: Bool {
        guard let edit = workspace.drawing.textEdit else { return false }
        if edit.isNew { return edit.drawing.kind == .note || !workspace.drawing.textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let original = edit.original else { return true }
        var next = edit.drawing
        next.text = workspace.drawing.textDraft
        return next != original
    }
    // These annotations are rendered by the reader overlay while their native display is suppressed.
    @ObservationIgnored private var vectorDisplayedAnnotations: Set<PDFAnnotation> = []

    var filename: String { imagePayload?.metadata.filename ?? recentFile.filename }
    var canEdit: Bool { canModify && document.allowsDocumentChanges && !document.isEncrypted }
    private(set) var writingFile = false
    private var allowsComments: Bool { document.allowsCommenting && !document.isEncrypted }
    var canAnnotate: Bool { canModify && allowsComments }
    var canEditCommentDraft: Bool {
        allowsComments && !integrityBlocked && pendingSave == nil && (!operationInProgress || writingFile)
    }
    var hasCommittedChanges: Bool { currentRevisionID != savedRevisionID }
    var hasChanges: Bool { hasCommittedChanges || hasMeaningfulDrawingDraft || hasUnsubmittedComment }
    var canUndo: Bool { canModify && history.canUndo }
    var canRedo: Bool { canModify && history.canRedo }


    init(recentFile: RecentDocument, document: PDFDocument, data: Data, url: URL,
         readingState: PDFReadingState = PDFReadingState(),
         image: ImageDocumentIO.Payload? = nil, packageURL: URL? = nil, version: DestinationVersion? = nil) {
        sourceImageURL = image != nil && !ImageDocumentIO.isPackage(url) ? url.standardizedFileURL : nil
        imagePayload = image
        imagePackageURL = packageURL
        packageVersion = packageURL.map { version ?? DestinationVersion($0, package: true) }
        self.recentFile = recentFile
        self.document = document
        self.readingState = readingState
        searchIndex = PDFSearchIndex(data: data)
        savedData = data
        savedVersion = version?.file ?? FileVersion(url: url)
        savedRevisionID = history.currentRevisionID
        DocumentSessions.shared.track(self)
    }

    func unlock(with password: String) -> Bool {
        guard document.unlock(withPassword: password) else { return false }
        unlockPassword = password
        searchIndex = PDFSearchIndex(data: savedData, password: password)
        return true
    }

    private var diskFile: RecentDocument {
        imagePackageURL.map { RecentDocument(url: $0) } ?? recentFile
    }

    private var diskVersion: DestinationVersion {
        if let packageVersion { return packageVersion }
        return DestinationVersion(file: savedVersion, members: nil)
    }

    func refreshIfChanged() async {
        guard canModify, !needsImageSaveLocation else { return }
        let file = diskFile
        let package = imagePayload != nil
        let version = try? await Self.readFileVersion(for: file, package: package)
        guard !Task.isCancelled, diskFile.url == file.url, canModify else { return }
        guard let version, version != diskVersion else {
            observedDiskVersion = nil
            if version != nil { deferredDiskVersion = nil }
            return
        }
        let previousObservation = observedDiskVersion
        observedDiskVersion = version
        guard previousObservation == version, deferredDiskVersion != version || !hasChanges else { return }
        do { try await refreshFromDisk(expectedVersion: version) }
        catch RefreshError.unsavedChanges { deferredDiskVersion = version }
        catch { if hasChanges { deferredDiskVersion = version } }
    }

    func refreshFromDisk() async throws {
        try await refreshFromDisk(expectedVersion: nil)
    }

    private func refreshFromDisk(expectedVersion: DestinationVersion?, discard: Bool = false) async throws {
        guard !operationInProgress, pendingSave == nil, !integrityBlocked || discard else { throw TransactionFailure.busy }
        guard !needsImageSaveLocation || discard else { return }
        let file = diskFile
        let package = imagePackageURL != nil
        operationInProgress = true
        defer { operationInProgress = false }
        let (data, image, version): (Data, ImageDocumentIO.Payload?, DestinationVersion)
        if needsImageSaveLocation, let sourceImageURL {
            let loaded = try await ImageDocumentIO.load(sourceImageURL, companion: nil)
            data = loaded.data
            image = loaded.image
            version = loaded.version
        } else {
            (data, image, version) = try await Self.readDiskSnapshot(for: file, package: package)
        }
        try Task.checkCancellation()
        guard diskFile.url == file.url, expectedVersion == nil || expectedVersion == version else { return }
        let sameImage = image?.source == imagePayload?.source && image?.metadata.sourceDigest == imagePayload?.metadata.sourceDigest && image?.metadata.filename == imagePayload?.metadata.filename
        if data == savedData && sameImage && !discard {
            savedVersion = version.file
            packageVersion = package ? version : nil
            deferredDiskVersion = nil
            return
        }
        guard discard || !hasChanges else { deferredDiskVersion = version; throw RefreshError.unsavedChanges }
        guard let updated = PDFDocument(data: data) else { throw RefreshError.unreadablePDF }
        let password = updated.isEncrypted ? unlockPassword : nil
        let unlockedWithPassword = updated.isLocked && password.map { updated.unlock(withPassword: $0) } == true
        guard updated.isLocked || updated.pageCount > 0 else { throw RefreshError.unreadablePDF }

        cancelTemporaryInteractions()
        workspace.commentIndex = []
        workspace.drawing = PDFDrawingSession()
        workspace.search = DocumentSearch()
        _ = setVectorDisplayedAnnotations([])
        resetHistory()
        savedData = data
        savedVersion = version.file
        packageVersion = package ? version : nil
        imagePayload = image
        deferredDiskVersion = nil
        observedDiskVersion = nil
        unlockPassword = unlockedWithPassword ? password : nil
        searchIndex = PDFSearchIndex(data: data, password: unlockPassword)
        if updated.pageCount > 0 {
            readingState.page = min(readingState.page, updated.pageCount)
            if let viewport = readingState.viewport, viewport.page > updated.pageCount { readingState.viewport = nil }
        }
        document = updated
        annotationRevision += 1
        layoutRevision += 1
    }

    var hasUnsubmittedComment: Bool {
        switch workspace.comment?.content {
        case .draft:
            return !workspace.commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .note(let annotation):
            return workspace.commentDraft != (PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? "")
        case nil:
            return false
        }
    }

    @concurrent
    private static func readFileVersion(for file: RecentDocument, package: Bool) async throws -> DestinationVersion {
        let url = try file.resolveURL()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return DestinationVersion(url, package: package)
    }

    @concurrent
    private static func readDiskSnapshot(for file: RecentDocument, package: Bool) async throws -> (Data, ImageDocumentIO.Payload?, DestinationVersion) {
        let url = try file.resolveURL()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let version = DestinationVersion(url, package: package)
        guard version.file != nil else { throw CocoaError(.fileReadUnknown) }
        let image = package ? try ImageDocumentIO.readPackage(url) : nil
        let data = try image?.pdf ?? Data(contentsOf: url)
        guard version == DestinationVersion(url, package: package) else { throw RefreshError.fileChangedDuringRead }
        return (data, image, version)
    }

    func rotate(page index: Int, by degrees: Int) {
        guard canEdit, let page = document.page(at: index) else { return }
        let next = (page.rotation + degrees + 360) % 360
        guard next != page.rotation else { return }
        _ = perform(PDFTransaction(rotations: [.init(page: transactionEngine.adapter.pageID(page), before: page.rotation, after: next)]),
                    title: "Rotate Page", pages: [index + 1])
    }

    func addMarkup(_ markup: PDFTextMarkup, style: PDFMarkupStyle, dark: Bool, to selection: PDFSelection) {
        guard capabilities.sourceText, canAnnotate else { return }
        var added: [PageAnnotation] = []
        var removed: [PageAnnotation] = []
        for (page, lines) in selectedLines(in: selection) {
            let previous = page.annotations.compactMap { annotation -> (PDFAnnotation, PDFMarkup)? in
                guard let existing = PDFMarkup(annotation), existing.kind == markup, existing.matches(lines),
                      !PDFMarkup.hasComment(annotation) else { return nil }
                return (annotation, existing)
            }
            if previous.count == 1, previous[0].1.style == style { continue }
            guard let annotation = PDFMarkup.makeAnnotation(markup, style: style, lines: lines, dark: dark) else {
                return
            }
            removed += previous.map { PageAnnotation(page: page, annotation: $0.0) }
            added.append(PageAnnotation(page: page, annotation: annotation))
        }
        guard !added.isEmpty else { return }
        _ = performAnnotations(added: added, removed: removed, title: "Apply \(markup.rawValue)")
    }

    func canEraseMarkup(in selection: PDFSelection) -> Bool {
        capabilities.sourceText && canAnnotate && !erasableMarkup(in: selection).isEmpty
    }

    func eraseMarkup(in selection: PDFSelection) {
        guard capabilities.sourceText, canAnnotate else { return }
        let removed = erasableMarkup(in: selection)
        guard !removed.isEmpty else { return }
        _ = performAnnotations(added: [], removed: removed, title: "Erase Markup")
    }

    private func erasableMarkup(in selection: PDFSelection) -> [PageAnnotation] {
        selectedLines(in: selection).flatMap { page, lines in
            page.annotations.compactMap { annotation in
                guard let markup = PDFMarkup(annotation), markup.overlaps(lines),
                      !PDFMarkup.hasComment(annotation) else { return nil }
                return PageAnnotation(page: page, annotation: annotation)
            }
        }
    }

    @discardableResult
    func addComment(_ contents: String, to selection: PDFSelection) -> PDFAnnotation? {
        guard capabilities.sourceText, canAnnotate, !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let commentID = UUID().uuidString
        var added: [PageAnnotation] = []
        for (page, lines) in selectedLines(in: selection) {
            guard let annotation = PDFMarkup.makeComment(contents, lines: lines, id: commentID) else { return nil }
            added.append(PageAnnotation(page: page, annotation: annotation))
        }
        guard !added.isEmpty, performAnnotations(added: added, removed: [], title: "Add Comment") else { return nil }
        return added.first?.annotation
    }

    @ObservationIgnored private var lastCommentEdit: (session: UUID, revision: UUID)?

    func updateComment(_ annotation: PDFAnnotation, text: String, session: UUID? = nil) -> Bool {
        guard canAnnotate, annotation.page?.document === document,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let before = PDFMarkup.commentText(in: annotation) ?? annotation.contents,
              before != text else { return false }
        let adapter = transactionEngine.adapter
        var changes: [PDFTransaction.Comment] = []
        var pages: [Int] = []
        for target in commentGroup(containing: annotation) {
            let field: PDFMarkup.CommentField = PDFMarkup.commentText(in: target) != nil ? .metadata : .contents
            guard let page = target.page, page.document === document,
                  let before = field.value(in: target) else { return false }
            if before == text { continue }
            changes.append(.init(page: adapter.pageID(page), annotation: adapter.annotationID(target), field: field, before: before, after: text))
            pages.append(document.index(for: page) + 1)
        }
        let transaction = PDFTransaction(comments: changes)
        var combined: PDFTransaction?
        if let session, lastCommentEdit?.session == session, lastCommentEdit?.revision == currentRevisionID,
           !history.hasFuture, history.canUndo, let previous = history.entries.last,
           Date().timeIntervalSince(previous.timestamp) < 15,
           previous.payload.comments.count == changes.count {
            let pairs = zip(previous.payload.comments, changes)
            if pairs.allSatisfy({ $0.annotation == $1.annotation && $0.page == $1.page && $0.after == $1.before }) {
                combined = PDFTransaction(comments: pairs.map { old, new in
                    .init(page: old.page, annotation: old.annotation, field: old.field, before: old.before, after: new.after)
                })
            }
        }
        guard perform(transaction, title: "Edit Comment", pages: pages, combined: combined) else { return false }
        lastCommentEdit = session.map { ($0, currentRevisionID) }
        return true
    }

    func deleteComment(_ annotation: PDFAnnotation) -> Bool {
        guard canAnnotate, let page = annotation.page, page.document === document,
              page.annotations.contains(where: { $0 === annotation }) else { return false }

        let isTextComment = (annotation.value(forAnnotationKey: .name) as? String)?.hasPrefix("gyrus-comment/") == true
        if isTextComment || annotation.type == "Text" {
            let targets = commentGroup(containing: annotation)
            var removed: [PageAnnotation] = []
            for target in targets {
                guard let targetPage = target.page, targetPage.document === document else { return false }
                removed.append(PageAnnotation(page: targetPage, annotation: target))
            }
            return performAnnotations(added: [], removed: removed, title: "Delete Comment")
        }

        // Comments attached to drawings or markup use their own PDF dictionary field.
        // Removing that field keeps the underlying annotation and its identity intact.
        guard let before = PDFMarkup.commentText(in: annotation) else { return false }
        let adapter = transactionEngine.adapter
        let change = PDFTransaction.Comment(page: adapter.pageID(page), annotation: adapter.annotationID(annotation),
                                            field: .metadata, before: before, after: nil)
        return perform(PDFTransaction(comments: [change]), title: "Delete Comment", pages: [document.index(for: page) + 1])
    }

    private func commentGroup(containing annotation: PDFAnnotation) -> [PDFAnnotation] {
        guard let name = annotation.value(forAnnotationKey: .name) as? String,
              name.hasPrefix("gyrus-comment/") else { return [annotation] }
        return (0..<document.pageCount).flatMap { index in
            (document.page(at: index)?.annotations ?? []).filter {
                $0.value(forAnnotationKey: .name) as? String == name && PDFMarkup.commentText(in: $0) != nil
            }
        }
    }

    @discardableResult
    func editDrawings(on page: PDFPage, putting drawings: [PDFDrawing] = [],
                      removing ids: Set<UUID> = [], title: String? = nil) -> Bool {
        guard canAnnotate, page.document === document, Set(drawings.map(\.id)).count == drawings.count,
              Set(drawings.map(\.id)).isDisjoint(with: ids) else { return false }
        let estimate = drawings.reduce(0) { $0 + 1024 + $1.points.count * 32 + $1.text.utf8.count + ($1.signaturePNG?.count ?? 0) }
        guard DocumentSessions.shared.canPrepare(estimate) else { reportTransactionError(TransactionFailure.memory); return false }
        let annotations = page.annotations
        let changedIDs = Set(drawings.map(\.id)).union(ids)
        let originals = annotations.enumerated().compactMap { index, annotation -> (Int, PDFAnnotation, UUID)? in
            guard let id = PDFDrawing.id(of: annotation), changedIDs.contains(id) else { return nil }
            return (index, annotation, id)
        }
        let existing = Dictionary(originals.map { ($0.2, ($0.0, $0.1)) },
                                  uniquingKeysWith: { first, _ in first })
        var changes: [DrawingChange] = []
        var nextIndex = annotations.count
        for drawing in drawings {
            let original = existing[drawing.id]
            if let original, PDFDrawing.read(original.1) == drawing { continue }
            guard let annotation = drawing.makeAnnotation(comment: original.flatMap({ PDFMarkup.commentText(in: $0.1) }))
            else { return false }
            changes.append(DrawingChange(index: original?.0 ?? nextIndex, before: original?.1, after: annotation))
            if original == nil { nextIndex += 1 }
        }
        for (index, annotation, id) in originals where ids.contains(id) {
            changes.append(DrawingChange(index: index, before: annotation, after: nil))
        }
        guard !changes.isEmpty else { return false }
        let actionTitle = title ?? (!ids.isEmpty ? "Delete Annotations" : originals.isEmpty ? "Add Annotation" : "Edit Annotations")
        return performDrawingChanges(changes, on: page, title: actionTitle)
    }

    func changeDrawingLayer(on page: PDFPage, selected ids: Set<UUID>, direction: PDFDrawingLayer) {
        guard canAnnotate, page.document === document, !ids.isEmpty else { return }
        let slots = page.annotations.enumerated().filter { PDFDrawing.id(of: $0.element) != nil }
        let original = slots.map(\.element)
        var reordered = original
        let selected: (PDFAnnotation) -> Bool = { annotation in
            PDFDrawing.id(of: annotation).map(ids.contains) ?? false
        }
        switch direction {
        case .back:
            reordered = original.filter(selected) + original.filter { !selected($0) }
        case .front:
            reordered = original.filter { !selected($0) } + original.filter(selected)
        case .backward:
            for index in reordered.indices.dropFirst()
            where selected(reordered[index]) && !selected(reordered[index - 1]) {
                reordered.swapAt(index, index - 1)
            }
        case .forward:
            for index in reordered.indices.dropLast().reversed()
            where selected(reordered[index]) && !selected(reordered[index + 1]) {
                reordered.swapAt(index, index + 1)
            }
        }
        let changes = zip(slots, reordered).compactMap { slot, annotation in
            slot.element === annotation ? nil : DrawingChange(index: slot.offset, before: slot.element, after: annotation)
        }
        if !changes.isEmpty { _ = performDrawingChanges(changes, on: page, title: direction.title, orderingOnly: true) }
    }

    func addPageComment(_ text: String, to target: PDFCommentDraftTarget) -> PDFAnnotation? {
        guard canAnnotate, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        switch target {
        case .text(let selection):
            return addComment(text, to: selection)
        case .point(let page, let bounds):
            guard page.document === document else { return nil }
            let annotation = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
            annotation.color = .systemYellow
            annotation.contents = text
            return performAnnotations(added: [PageAnnotation(page: page, annotation: annotation)], removed: [], title: "Add Comment") ? annotation : nil
        case .drawing(let page, let id):
            guard page.document === document,
                  let index = page.annotations.firstIndex(where: { PDFDrawing.id(of: $0) == id }) else { return nil }
            let original = page.annotations[index]
            guard PDFMarkup.commentText(in: original) == nil,
                  let annotation = PDFDrawing.read(original)?.makeAnnotation(comment: text) else { return nil }
            return performDrawingChanges([DrawingChange(index: index, before: original, after: annotation)], on: page, title: "Add Comment") ? annotation : nil
        }
    }

    private func selectedLines(in selection: PDFSelection) -> [(PDFPage, [CGRect])] {
        var linesByPage: [PDFPage: [CGRect]] = [:]
        for line in selection.selectionsByLine() {
            for page in line.pages where page.document === document {
                let bounds = line.bounds(for: page)
                guard !bounds.isEmpty, bounds.minX.isFinite, bounds.minY.isFinite,
                      bounds.maxX.isFinite, bounds.maxY.isFinite else { continue }
                linesByPage[page, default: []].append(bounds)
            }
        }
        return selection.pages.compactMap { page in
            guard let lines = linesByPage[page] else { return nil }
            return (page, lines)
        }
    }

    func undo() {
        guard canUndo, resolveDraftsForNavigation() else { return }
        restore(to: history.cursor - 1)
    }

    func redo() {
        guard canRedo, resolveDraftsForNavigation() else { return }
        restore(to: history.cursor + 1)
    }

    func restoreRevision(_ revision: UUID) {
        guard canModify, let position = history.position(of: revision), history.canRestore(to: position),
              resolveDraftsForNavigation() else { return }
        guard let target = history.position(of: revision) else {
            historyError = "The requested revision was removed when the draft was committed."
            return
        }
        restore(to: target)
    }

    private func resolveDraftsForNavigation() -> Bool {
        guard hasMeaningfulDrawingDraft || hasUnsubmittedComment else { return true }
        let alert = NSAlert()
        alert.messageText = "Finish editing before navigating History?"
        alert.informativeText = "Commit or discard the unfinished draft before restoring another revision."
        alert.addButton(withTitle: "Commit")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel Navigation")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return commitDrafts()
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    private func restore(to position: Int) {
        guard canModify, history.canRestore(to: position) else { return }
        let path = history.transition(to: position)
        guard DocumentSessions.shared.canPrepare(path.reduce(0) { $0 + $1.entry.retainedBytes }) else {
            historyError = "This revision jump requires more temporary memory. Restore a nearer revision first."
            return
        }
        operationInProgress = true
        defer { operationInProgress = false; transactionEngine.adapter.prune() }
        cancelTemporaryInteractions()
        _ = setVectorDisplayedAnnotations([])
        let transition = path
        do {
            try transactionEngine.execute(transition.map { ($0.entry, $0.reverse) }, on: document)
            lastCommentEdit = nil
            history.finishRestoration(to: position)
            publishChanges(transition.map(\.entry.payload))
        } catch {
            if !transactionEngine.blocked, let id = transactionEngine.failedTransactionID,
               [TransactionFailure.invalidTransition, .invalidResource].contains(error as? TransactionFailure ?? .verification) { history.invalidate(id) }
            reportTransactionError(error)
        }
    }

    func clearHistory(confirm: Bool = true) {
        guard canModify, !history.entries.isEmpty else { return }
        if confirm && !confirmAction("Clear History?", message: "All revisions of “\(filename)” will be permanently removed.", button: "Clear History") { return }
        history.clear()
        transactionEngine.adapter.prune()
    }

    private func resetHistory() {
        history = HistoryEngine()
        savedRevisionID = currentRevisionID
        transactionEngine.reset()
        integrityBlocked = false
        historyError = nil
    }

    func retryRollback() {
        guard integrityBlocked, !operationInProgress else { return }
        do {
            try transactionEngine.retryRollback()
            integrityBlocked = false
            historyError = nil
            annotationRevision += 1
            layoutRevision += 1
        } catch { reportTransactionError(error) }
    }

    func discardAndReload() async throws {
        guard confirmAction("Reload “\(filename)”?", message: "Unsaved changes and History will be discarded.", button: "Reload") else { return }
        try await refreshFromDisk(expectedVersion: nil, discard: true)
    }

    private func cancelTemporaryInteractions() {
        workspace.drawing.cancelDrafts()
        workspace.textSelection = nil
        workspace.textSelectionMenuAnchor = nil
        workspace.selectionDismissal = UUID()
        workspace.comment = nil
        workspace.commentDraft = ""
        workspace.commentPosition = nil
        workspace.commentCardFrame = nil
        workspace.emphasizedComment = nil
        workspace.pageJump = nil
    }

    @discardableResult
    func finishDrawingText() -> Bool {
        let session = workspace.drawing
        guard let edit = session.textEdit else { return true }
        var drawing = edit.drawing
        drawing.text = session.textDraft
        if edit.isNew && drawing.kind != .note && drawing.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            session.cancelTextEdit()
            return true
        }
        if drawing.kind != .note, edit.isNew || drawing.text != edit.drawing.text {
            let bounds = drawing.bounds
            let size = drawing.inlineTextSize(drawing.text, growsHorizontally: edit.isNew)
            drawing.points = [CGPoint(x: bounds.minX, y: bounds.maxY - size.height),
                              CGPoint(x: bounds.minX + size.width, y: bounds.maxY)]
        }
        guard (!edit.isNew && drawing == edit.original) || editDrawings(on: edit.page, putting: [drawing], title: edit.isNew ? "Add \(drawing.kind.rawValue.capitalized)" : "Edit Text") else { return false }
        session.finishPlacement(of: drawing.kind)
        if session.tool == .select { session.select([drawing], on: edit.page) }
        session.cancelTextEdit()
        return true
    }

    @discardableResult
    private func commitDrafts() -> Bool {
        guard finishDrawingText() else { return false }
        guard hasUnsubmittedComment, let comment = workspace.comment else { return true }
        switch comment.content {
        case .draft(let target):
            guard let annotation = addPageComment(workspace.commentDraft, to: target) else { return false }
            workspace.comment = PDFComment(anchor: comment.anchor, content: .note(annotation))
        case .note(let annotation):
            guard updateComment(annotation, text: workspace.commentDraft) else { return false }
        }
        return true
    }

    func save() throws {
        guard canModify else { throw TransactionFailure.busy }
        guard commitDrafts() else { throw SaveError.draftFailed }
        guard hasCommittedChanges else { return }
        try write(to: saveDestination(), checkOriginal: true)
    }

    func saveAsync() async throws {
        guard canModify else { throw TransactionFailure.busy }
        guard commitDrafts() else { throw SaveError.draftFailed }
        guard hasCommittedChanges else { return }
        try await writeAsync(to: saveDestination(), checkOriginal: true)
    }

    private func saveDestination() throws -> URL {
        if imagePayload != nil {
            guard let imagePackageURL else { throw ImageDocumentIO.failure("Choose Save As to save an editable Gyrus image document.") }
            return imagePackageURL
        }
        return try recentFile.resolveURL()
    }

    func write(to url: URL, checkOriginal: Bool = false) throws {
        let request = try prepareSave(to: url, checkOriginal: checkOriginal)
        guard DocumentSessions.shared.reserve(request.destination, for: id) else { throw TransactionFailure.busy }
        operationInProgress = true
        defer { operationInProgress = false; DocumentSessions.shared.release(request.destination, for: id) }
        try finishSave(SaveService.write(request), request: request)
    }

    func writeAsync(to url: URL, checkOriginal: Bool = false) async throws {
        let request = try prepareSave(to: url, checkOriginal: checkOriginal)
        guard DocumentSessions.shared.reserve(request.destination, for: id) else { throw TransactionFailure.busy }
        operationInProgress = true
        defer { operationInProgress = false; DocumentSessions.shared.release(request.destination, for: id) }
        writingFile = true
        defer { writingFile = false }
        try finishSave(await SaveService.writeAsync(request), request: request)
    }

    private func prepareSave(to url: URL, checkOriginal: Bool) throws -> SaveRequest {
        guard canSaveAs, DocumentSessions.shared.existing(for: url, excluding: id) == nil else { throw TransactionFailure.busy }
        guard !DocumentSessions.shared.isProtected(url) else { throw SaveError.uncertain }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if let pendingSave {
            guard !checkOriginal, !DocumentSessions.sameFile(url, pendingSave.request.destination) else { throw SaveError.uncertain }
        } else if !commitDrafts() { throw SaveError.draftFailed }
        let original: Bool
        let expected = DestinationVersion(url, package: imagePayload != nil)
        if imagePayload != nil {
            guard ImageDocumentIO.isPackage(url) else { throw ImageDocumentIO.failure("Save editable image annotations as a .gyrusimage document.") }
            original = checkOriginal || ImageDocumentIO.sameFile(url, imagePackageURL)
            if original && packageVersion != expected { throw SaveError.fileChanged }
        } else {
            original = checkOriginal || DocumentSessions.sameFile(url, recentFile.url)
            if original && (savedVersion == nil || savedVersion != expected.file) { throw SaveError.fileChanged }
        }
        let data: Data
        if hasCommittedChanges {
            guard let updated = dataWithStandardHighlightColors(), PDFDocument(data: updated)?.pageCount == document.pageCount else { throw SaveError.serializationFailed }
            data = updated
        } else { data = savedData }
        return SaveRequest(revision: currentRevisionID, destination: url, data: data, image: imagePayload,
                           expectedVersion: expected, previousPDF: original ? savedData : nil, saveAs: !checkOriginal)
    }

    func reconcileSave() async throws {
        guard let pendingSave, !operationInProgress else { return }
        operationInProgress = true
        defer { operationInProgress = false }
        try finishSave(await SaveService.reconcileAsync(pendingSave), request: pendingSave.request)
    }

    private func finishSave(_ outcome: SaveOutcome, request attempted: SaveRequest) throws {
        let resolvingPending = pendingSave.map { DocumentSessions.sameFile($0.request.destination, attempted.destination) } ?? false
        switch outcome {
        case .success(let receipt):
            let request = receipt.request
            guard request.revision == currentRevisionID else { throw SaveError.uncertain }
            pendingSave = nil
            DocumentSessions.shared.resolveDestination(request.destination)
            savedData = request.data
            savedVersion = receipt.version.file
            observedDiskVersion = nil
            deferredDiskVersion = nil
            if request.saveAs { history = HistoryEngine() }
            savedRevisionID = currentRevisionID
            if imagePayload != nil {
                imagePackageURL = request.destination
                if let image = request.image { imagePayload = .init(source: image.source, pdf: request.data, metadata: image.metadata) }
                packageVersion = receipt.version
                if let sourceImageURL { ImageCompanions.record(source: sourceImageURL, package: request.destination) }
            }
            if request.saveAs {
                recentFile = RecentDocument(url: request.destination)
                readingState.store(for: recentFile.url)
            }
        case .failure(let message):
            if resolvingPending { pendingSave = nil }
            DocumentSessions.shared.resolveDestination(attempted.destination)
            throw ImageDocumentIO.failure(message)
        case .conflict(let message):
            if resolvingPending { pendingSave = nil }
            DocumentSessions.shared.resolveDestination(attempted.destination)
            if DocumentSessions.sameFile(attempted.destination, diskFile.url) {
                deferredDiskVersion = DestinationVersion(attempted.destination, package: imagePayload != nil)
            }
            throw ImageDocumentIO.failure(message)
        case .uncertain(let pending):
            pendingSave = pending
            DocumentSessions.shared.protectDestination(pending.request.destination)
            throw SaveError.uncertain
        }
    }

    func exportImage(to url: URL, asPDF: Bool) throws {
        guard canModify, commitDrafts() else { throw SaveError.draftFailed }
        guard imagePayload != nil else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if asPDF {
            guard let data = dataWithStandardHighlightColors() else { throw SaveError.serializationFailed }
            try data.write(to: url, options: .atomic)
        } else {
            guard let page = document.page(at: 0) else { throw SaveError.serializationFailed }
            let rotation = page.rotation
            let drawings = page.annotations.compactMap { annotation in PDFDrawing.read(annotation).map { (annotation, $0, annotation.shouldDisplay) } }
            for (annotation, _, _) in drawings { annotation.shouldDisplay = false }
            page.rotation = 0
            defer {
                page.rotation = rotation
                for (annotation, _, displayed) in drawings { annotation.shouldDisplay = displayed }
            }
            let bounds = page.bounds(for: .mediaBox)
            let size = rotation % 180 != 0 ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
            guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw SaveError.serializationFailed }
            switch rotation {
            case 90: context.translateBy(x: 0, y: size.height); context.rotate(by: -.pi / 2)
            case 180: context.translateBy(x: size.width, y: size.height); context.rotate(by: .pi)
            case 270: context.translateBy(x: size.width, y: 0); context.rotate(by: .pi / 2)
            default: break
            }
            page.draw(with: .mediaBox, to: context)
            for (_, drawing, _) in drawings { drawing.drawAppearance(in: context) }
            guard let image = context.makeImage(),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw SaveError.serializationFailed
            }
            try data.write(to: url, options: .atomic)
        }
    }

    func setVectorDisplayedAnnotations(_ candidates: Set<PDFAnnotation>) -> Set<PDFPage> {
        let next = candidates.filter { $0.shouldDisplay || vectorDisplayedAnnotations.contains($0) }
        let restored = vectorDisplayedAnnotations.subtracting(next)
        let suppressed = next.subtracting(vectorDisplayedAnnotations)
        vectorDisplayedAnnotations = next
        for annotation in restored { annotation.shouldDisplay = true }
        for annotation in suppressed { annotation.shouldDisplay = false }
        return Set(restored.union(suppressed).compactMap(\.page))
    }

    func isVectorDisplayed(_ annotation: PDFAnnotation) -> Bool {
        vectorDisplayedAnnotations.contains(annotation)
    }

    func thumbnail(for page: PDFPage, size: CGSize) -> NSImage {
        withNativeDrawingVisibility(on: page) { page.thumbnail(of: size, for: .cropBox) }
    }

    private func withNativeDrawingVisibility<Result>(on page: PDFPage? = nil, _ operation: () -> Result) -> Result {
        // The visibility flag is part of the PDF annotation, so restore it during native rendering and saving.
        let annotations = vectorDisplayedAnnotations.filter { page == nil || $0.page === page }
        for annotation in annotations { annotation.shouldDisplay = true }
        defer { for annotation in annotations { annotation.shouldDisplay = false } }
        return operation()
    }

    private func dataWithStandardHighlightColors() -> Data? {
        var viewedColors: [(PDFAnnotation, NSColor)] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                guard let color = PDFMarkup.highlightColor(for: annotation, dark: false),
                      annotation.color != color else { continue }
                viewedColors.append((annotation, annotation.color))
                annotation.color = color
            }
        }
        defer {
            for (annotation, color) in viewedColors { annotation.color = color }
        }
        return withNativeDrawingVisibility { document.dataRepresentation() }
    }

    @discardableResult
    private func perform(_ transaction: PDFTransaction, title: String, pages: [Int], combined: PDFTransaction? = nil, supplied: [UUID: PDFAnnotation] = [:]) -> Bool {
        guard canModify, !transaction.isEmpty else { return false }
        operationInProgress = true
        defer { operationInProgress = false; transactionEngine.adapter.prune() }
        if history.hasFuture && !(confirmTruncation?() ?? confirmAction("Replace later revisions?", message: "This edit will permanently remove subsequent revisions from History.", button: "Continue")) { return false }
        let entry = HistoryEntry(title: title, pages: Array(Set(pages)).sorted(), payload: transaction, retainedBytes: transaction.retainedBytes)
        guard let clearing = DocumentSessions.shared.admit(entry.retainedBytes, for: self) else { return false }
        _ = setVectorDisplayedAnnotations([])
        do {
            try transactionEngine.execute([(entry, false)], on: document, supplied: supplied)
            for tab in clearing { tab.clearForAdmission() }
            // Execute only the latest delta. Undo needs the start of the entire typing session.
            if let combined, !clearing.contains(where: { $0 === self }) {
                history.commit(HistoryEntry(title: title, pages: entry.pages, payload: combined,
                                            retainedBytes: combined.retainedBytes), replacingLast: true)
            } else {
                history.commit(entry)
            }
            DocumentSessions.shared.sampleProcessMemory()
            publishChanges([transaction])
            return true
        } catch {
            reportTransactionError(error)
            return false
        }
    }

    func clearForAdmission() { history.clear() }

    private func publishChanges(_ transactions: [PDFTransaction]) {
        if transactions.contains(where: { !$0.rotations.isEmpty }) { layoutRevision += 1 }
        if transactions.contains(where: { !$0.pages.isEmpty || !$0.comments.isEmpty }) { annotationRevision += 1 }
        if hasChanges { isPreview = false }
    }

    private func reportTransactionError(_ error: Error) {
        integrityBlocked = transactionEngine.blocked
        historyError = error.localizedDescription
        if integrityBlocked { cancelTemporaryInteractions() }
    }

    func dismissHistoryError() { historyError = nil }

    func confirmAction(_ title: String, message: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func performAnnotations(added: [PageAnnotation], removed: [PageAnnotation], title: String) -> Bool {
        let affectedPages = Set((added + removed).map(\.page))
        let estimate = (added + removed).reduce(0) { $0 + AnnotationSnapshot.estimate($1.annotation) }
        guard DocumentSessions.shared.canPrepare(estimate) else { reportTransactionError(TransactionFailure.memory); return false }
        let adapter = transactionEngine.adapter
        var transaction = PDFTransaction()
        var supplied: [UUID: PDFAnnotation] = [:]
        do {
            for page in affectedPages {
                guard page.document === document else { throw TransactionFailure.invalidTransition }
                let inserting = added.filter { $0.page === page }.map(\.annotation)
                let removing = removed.filter { $0.page === page }.map(\.annotation)
                let removingIDs = Set(removing.map(ObjectIdentifier.init))
                let next = page.annotations.filter { !removingIDs.contains(ObjectIdentifier($0)) } + inserting
                if let change = try adapter.changes(on: page, next: next, replacing: [],
                                                      affected: removing + inserting, displayed: logicalDisplay) {
                    transaction.pages.append(change)
                }
                for annotation in inserting { supplied[adapter.annotationID(annotation)] = annotation }
            }
            return perform(transaction, title: title, pages: affectedPages.map { document.index(for: $0) + 1 }, supplied: supplied)
        } catch { reportTransactionError(error); return false }
    }

    private func performDrawingChanges(_ changes: [DrawingChange], on page: PDFPage, title: String, orderingOnly: Bool = false) -> Bool {
        let current = page.annotations
        let removed = changes.compactMap(\.before)
        let removedIDs = Set(removed.map(ObjectIdentifier.init))
        var next = current.filter { !removedIDs.contains(ObjectIdentifier($0)) }
        var deletedBefore = 0
        var replacements: [(PDFAnnotation, PDFAnnotation)] = []
        let adapter = transactionEngine.adapter
        for change in changes.sorted(by: { $0.index < $1.index }) {
            if let after = change.after {
                let index = change.index - deletedBefore
                guard (0...next.count).contains(index) else { return false }
                next.insert(after, at: index)
                if !orderingOnly, let before = change.before { replacements.append((before, after)) }
            } else { deletedBefore += 1 }
        }
        let added = changes.compactMap(\.after)
        do {
            guard let change = try adapter.changes(on: page, next: next, replacing: replacements,
                                                    affected: removed + added, displayed: logicalDisplay) else { return false }
            let supplied = Dictionary(uniqueKeysWithValues: added.map { (adapter.annotationID($0), $0) })
            return perform(PDFTransaction(pages: [change]), title: title, pages: [document.index(for: page) + 1], supplied: supplied)
        } catch { reportTransactionError(error); return false }
    }

    private func logicalDisplay(_ annotation: PDFAnnotation) -> Bool { annotation.shouldDisplay || isVectorDisplayed(annotation) }

    private struct DrawingChange {
        let index: Int
        let before: PDFAnnotation?
        let after: PDFAnnotation?
    }

    private struct PageAnnotation {
        let page: PDFPage
        let annotation: PDFAnnotation
    }

    private nonisolated enum RefreshError: LocalizedError {
        case unsavedChanges
        case unreadablePDF
        case fileChangedDuringRead

        var errorDescription: String? {
            switch self {
            case .unsavedChanges: "The file changed on disk. Your unsaved edits are still open."
            case .unreadablePDF: "The updated file could not be opened as a PDF."
            case .fileChangedDuringRead: "The file changed while it was being read. Try refreshing again."
            }
        }
    }

    private enum SaveError: LocalizedError {
        case fileChanged
        case serializationFailed
        case uncertain
        case draftFailed

        var errorDescription: String? {
            switch self {
            case .fileChanged: "The original file has changed or moved. Use Save As to save your edits to a different file."
            case .serializationFailed: "The edited PDF could not be created."
            case .uncertain: "The save could not be verified. Retry verification or Save As to a separate destination."
            case .draftFailed: "The unfinished edit could not be committed."
            }
        }
    }
}

