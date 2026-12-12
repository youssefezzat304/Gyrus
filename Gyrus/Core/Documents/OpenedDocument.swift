import PDFKit
import SwiftUI

@Observable
@MainActor final class OpenedDocument: Identifiable {
    let id = UUID()
    let recoveryStore: RecoveryStore
    @ObservationIgnored private var journal: HistoryJournal!
    @ObservationIgnored private var historyLoadTask: Task<Void, Never>?
    @ObservationIgnored private var journalTail: Task<Void, Never>?
    @ObservationIgnored private var historyControlTask: Task<Void, Never>?
    @ObservationIgnored private var commentActivity: UUID?
    @ObservationIgnored private var checkpointTask: Task<Void, Never>?
    @ObservationIgnored private var historySource: PDFDocument!
    private var nextJournalRevision = 0
    private var historyGeneration = UUID()
    private var checkpointGeneration = UUID()
    private var sourceSaveInFlight = false
    @ObservationIgnored private var deferredHistoryMetadata: RecoveryRecord?
    private var pendingHistoryWrites = 0
    private var pendingHistoryBytes = 0
    private var checkpointRunning = false
    private var checkpointNeeded = false
    private var editsSinceCheckpoint = 0
    private var bytesSinceCheckpoint = 0
    private var historyLoading = true
    private var historyLoadFailed = false
    private var backlogActivity: UUID?
    var editingBlocked: Bool { historyLoading || historyLoadFailed || journalFailure != nil || pendingHistoryWrites >= 1024 || pendingHistoryBytes >= 64 * 1024 * 1024 || BackgroundActivityRegistry.shared.blocksEditing(id) }

    @ObservationIgnored private var commentWriter: CommentAutosave!
    private var commentState = CommentState(comments: [], draft: nil)
    private var commentGeneration = 0
    private var commentRevision = 0
    private var commentCompletedRevision = 0
    private var commentMaterializationRevision = 0
    private var commentWriteInFlight = false
    @ObservationIgnored private var commentGroups: [String: [PDFAnnotation]] = [:]
    var commentSaveError: String?
    var commentSaveStatus: String {
        if let commentSaveError { return commentSaveError }
        if commentWriteInFlight || commentCompletedRevision < commentRevision { return "Saving comments…" }
        if commentState.draft != nil { return "Draft saved" }
        return needsImageSaveLocation || requiresRecoverySaveAs ? "Saved locally — Save As to export" : "Comments saved"
    }

    var isPreview = false
    let workspace = WorkspaceRuntime()
    private(set) var document: PDFDocument
    let sourceImageURL: URL?
    let imagePayload: ImageDocumentIO.Payload?
    private(set) var imagePackageURL: URL?
    private var packageVersion: FileVersion?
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
    @ObservationIgnored private var observedDiskVersion: FileVersion?
    private var deferredDiskVersion: FileVersion?
    var hasDeferredDiskRefresh: Bool {
        deferredDiskVersion != nil && (hasChanges || hasUnsubmittedComment)
    }
    @ObservationIgnored private var unlockPassword: String?
    var recoveryDiscarded = false
    var requiresRecoverySaveAs = false {
        didSet {
            guard requiresRecoverySaveAs, !oldValue, commentWriter != nil else { return }
            commentGeneration += 1
            commentWriter = CommentAutosave(root: recoveryStore.root,
                file: recentFile.url.appendingPathExtension("recovered-" + id.uuidString))
            enqueueComments(materialize: false)
        }
    }
    var recovery: RecoveryRecord?
    var recoveryError: String?
    private var journalFailure: String?
    var showsHistoryBranchWarning = false
    @ObservationIgnored private var pendingHistoryEdit: Edit.Action?
    @ObservationIgnored private var pendingHistoryDocument: ObjectIdentifier?
    @ObservationIgnored private var pendingHistoryCursor: Int?
    @ObservationIgnored private var pendingHistoryTip: UUID?
    var historyLimit: Int { min(512, max(64, UserDefaults.standard.object(forKey: "historyCapacity") as? Int ?? 100)) }
    var historyEntries: [HistoryAction] { recovery?.history.entries ?? [] }
    var historyCursor: Int { recovery?.history.cursor ?? 0 }
    private var savedEditID: UUID?
    private var undoStack: [Edit] = []
    private var redoStack: [Edit] = []
    // These annotations are rendered by the reader overlay while their native display is suppressed.
    @ObservationIgnored private var vectorDisplayedAnnotations: Set<PDFAnnotation> = []

    var filename: String { imagePayload?.metadata.filename ?? recentFile.filename }
    var canEdit: Bool { !editingBlocked && document.allowsDocumentChanges && !document.isEncrypted }
    var canAnnotate: Bool { !editingBlocked && document.allowsCommenting && !document.isEncrypted }
    var hasChanges: Bool {
        (recovery.map { $0.history.currentDigest != $0.history.savedDigest } ?? (undoStack.last?.id != savedEditID)) || workspace.drawing.textEdit.map {
            $0.isNew || workspace.drawing.textDraft != $0.drawing.text
        } == true
    }
    private var canMoveHistory: Bool { !editingBlocked && pendingHistoryEdit == nil && !hasUnsubmittedComment && workspace.drawing.textEdit == nil }
    var canUndo: Bool { canMoveHistory && (recovery.map { $0.history.cursor > 0 } ?? !undoStack.isEmpty) }
    var canRedo: Bool { canMoveHistory && (recovery.map { $0.history.cursor < $0.history.entries.count } ?? !redoStack.isEmpty) }

    init(recentFile: RecentDocument, document: PDFDocument, data: Data, url: URL,
         readingState: PDFReadingState = PDFReadingState(),
         image: ImageDocumentIO.Payload? = nil, packageURL: URL? = nil, recoveryStore: RecoveryStore = .shared,
         historyJournal: HistoryJournal? = nil) {
        self.recoveryStore = recoveryStore
        sourceImageURL = image != nil && !ImageDocumentIO.isPackage(url) ? url.standardizedFileURL : nil
        imagePayload = image
        imagePackageURL = packageURL
        packageVersion = packageURL.flatMap { FileVersion(url: $0.appendingPathComponent("annotations.pdf")) }
        self.recentFile = recentFile
        self.document = document
        self.readingState = readingState
        searchIndex = PDFSearchIndex(data: data)
        savedData = data
        savedVersion = FileVersion(url: url)
        commentWriter = CommentAutosave(root: recoveryStore.root, file: packageURL ?? url)
        HistoryCodec.tag(document)
        historySource = PDFDocument(data: data)
        if let historySource { HistoryCodec.tag(historySource) }
        journal = historyJournal ?? (recoveryStore.root == RecoveryStore.shared.root ? .shared : HistoryJournal(root: recoveryStore.root))
        BackgroundActivityRegistry.shared.name(document: id, filename: filename)
        let token = BackgroundActivityRegistry.shared.begin("Converting history", document: id, blocksEditing: true)
        historyLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.historyLoading = false; BackgroundActivityRegistry.shared.end(token) }
            do {
                if let record = try await self.journal.load(packageURL ?? url) {
                    if await self.historyMatchesSource(record, data: data) {
                        guard self.recovery == nil else { return }
                        self.recovery = record
                        self.nextJournalRevision = record.journalRevision ?? 0
                        self.historySource = PDFDocument(data: record.history.sourceBaseline ?? record.history.baseline)
                        if let source = self.historySource { HistoryCodec.tag(source) }
                        try await self.journal.save(record)
                    }
                }
            } catch { self.historyLoadFailed = true; self.recoveryError = "History could not be loaded: \(error.localizedDescription)" }
        }
        do {
            if let state = try commentWriter.load() {
                commentState = state
                CommentIO.apply(state.comments, to: document)
                collectComments()
                restoreCommentDraft()
            } else { collectComments() }
        } catch { commentSaveError = "Comments could not be loaded: \(error.localizedDescription)" }
        commentState.file = recentFile
    }

    func unlock(with password: String) -> Bool {
        guard document.unlock(withPassword: password) else { return false }
        unlockPassword = password
        searchIndex = PDFSearchIndex(data: savedData, password: password)
        return true
    }

    func refreshIfChanged() async {
        guard !commentWriteInFlight, !sourceSaveInFlight, !editingBlocked else { return }
        let file = recentFile
        let version = try? await Self.readFileVersion(for: file)
        guard !Task.isCancelled, recentFile == file else { return }
        guard let version, version != savedVersion else {
            observedDiskVersion = nil
            if version != nil { deferredDiskVersion = nil }
            return
        }

        // Wait for the same version on two successive checks before reading the PDF.
        let previousObservation = observedDiskVersion
        observedDiskVersion = version
        guard previousObservation == version,
              deferredDiskVersion != version || (!hasChanges && !hasUnsubmittedComment) else { return }
        do {
            try await refreshFromDisk(expectedVersion: version)
        } catch RefreshError.unsavedChanges {
            deferredDiskVersion = version
        } catch {
            // Keep the current document open and retry on the next check.
        }
    }

    func refreshFromDisk() async throws {
        try await flushCommentsAsync()
        try await refreshFromDisk(expectedVersion: nil)
    }

    private func refreshFromDisk(expectedVersion: FileVersion?) async throws {
        guard imagePayload == nil, !sourceSaveInFlight else { return }
        let activity = BackgroundActivityRegistry.shared.begin("Refreshing PDFs", document: id, blocksEditing: true, priority: 2)
        defer { BackgroundActivityRegistry.shared.end(activity) }
        try await flushHistory()
        let file = recentFile
        let previousVersion = savedVersion
        let (data, version) = try await Self.readPDFSnapshot(for: file)
        try Task.checkCancellation()
        guard recentFile == file, savedVersion == previousVersion,
              expectedVersion == nil || expectedVersion == version else { return }
        if data == savedData {
            savedVersion = version
            deferredDiskVersion = nil
            return
        }

        guard !hasChanges, !hasUnsubmittedComment else { throw RefreshError.unsavedChanges }
        guard let updated = PDFDocument(data: data) else { throw RefreshError.unreadablePDF }
        let password = updated.isEncrypted ? unlockPassword : nil
        let unlockedWithPassword = updated.isLocked && password.map { updated.unlock(withPassword: $0) } == true
        guard updated.isLocked || updated.pageCount > 0 else { throw RefreshError.unreadablePDF }

        workspace.pageJump = nil
        workspace.textSelection = nil
        workspace.comment = nil
        workspace.commentDraft = ""
        workspace.commentPosition = nil
        workspace.commentCardFrame = nil
        workspace.emphasizedComment = nil
        workspace.commentIndex = []
        workspace.drawing = PDFDrawingSession()
        workspace.search = DocumentSearch()
        _ = setVectorDisplayedAnnotations([])
        if var previous = recovery {
            previous.needsRecovery = true
            try await journal.save(previous)
        }
        checkpointGeneration = UUID()
        historyGeneration = UUID()
        checkpointTask?.cancel()
        recovery = nil
        undoStack.removeAll()
        redoStack.removeAll()
        savedEditID = nil
        savedData = data
        savedVersion = version
        deferredDiskVersion = nil
        unlockPassword = unlockedWithPassword ? password : nil
        searchIndex = PDFSearchIndex(data: data, password: unlockPassword)
        if updated.pageCount > 0 {
            readingState.page = min(readingState.page, updated.pageCount)
            if let viewport = readingState.viewport, viewport.page > updated.pageCount {
                readingState.viewport = nil
            }
        }
        document = updated
        HistoryCodec.tag(updated)
        historySource = PDFDocument(data: data)
        if let source = historySource { HistoryCodec.tag(source) }
        commentState = CommentState(comments: [], draft: nil)
        commentGroups = [:]
        collectComments()
        enqueueComments(materialize: false)
        annotationRevision += 1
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
    private static func readFileVersion(for file: RecentDocument) async throws -> FileVersion? {
        let url = try file.resolveURL()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return FileVersion(url: url)
    }

    @concurrent
    private static func readPDFSnapshot(for file: RecentDocument) async throws -> (Data, FileVersion) {
        let url = try file.resolveURL()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let version = FileVersion(url: url) else { throw CocoaError(.fileReadUnknown) }
        let data = try Data(contentsOf: url)
        guard version == FileVersion(url: url) else { throw RefreshError.fileChangedDuringRead }
        return (data, version)
    }

    func rotate(page index: Int, by degrees: Int) {
        guard canEdit, let page = document.page(at: index) else { return }
        let next = (page.rotation + degrees + 360) % 360
        perform(.rotation(page: page, before: page.rotation, after: next))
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
                continue
            }
            removed += previous.map { PageAnnotation(page: page, annotation: $0.0) }
            added.append(PageAnnotation(page: page, annotation: annotation))
        }
        guard !added.isEmpty else { return }
        perform(.annotations(added: added, removed: removed))
    }

    func canEraseMarkup(in selection: PDFSelection) -> Bool {
        capabilities.sourceText && canAnnotate && !erasableMarkup(in: selection).isEmpty
    }

    func eraseMarkup(in selection: PDFSelection) {
        guard capabilities.sourceText, canAnnotate else { return }
        let removed = erasableMarkup(in: selection)
        guard !removed.isEmpty else { return }
        perform(.annotations(added: [], removed: removed))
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
        let added = selectedLines(in: selection).compactMap { page, lines in
            PDFMarkup.makeComment(contents, lines: lines, id: commentID).map { PageAnnotation(page: page, annotation: $0) }
        }
        guard !added.isEmpty else { return nil }
        applyCommentAction(.annotations(added: added, removed: []))
        return added.first?.annotation
    }

    func updateComment(_ annotation: PDFAnnotation, text: String) -> Bool {
        guard canAnnotate, annotation.page?.document === document,
              let before = PDFMarkup.commentText(in: annotation) ?? annotation.contents,
              before != text else { return false }
        let name = annotation.value(forAnnotationKey: .name) as? String
        let targets: [PDFAnnotation]
        if let name, name.hasPrefix("gyrus-comment/") {
            targets = commentGroups[name] ?? [annotation]
        } else {
            targets = [annotation]
        }
        if text.isEmpty && !before.isEmpty { commentWriter.archive(commentState) }
        for target in targets { PDFMarkup.setCommentText(text, on: target) }
        workspace.commentIndex = workspace.commentIndex.map { marker in
            guard targets.contains(where: { $0 === marker.annotation }) else { return marker }
            return CommentMarker(id: marker.id, number: marker.number, pageNumber: marker.pageNumber,
                page: marker.page, annotation: marker.annotation, bounds: marker.bounds, textBounds: marker.textBounds, text: text)
        }
        for annotation in targets { collectComment(annotation) }
        autosaveComments()
        return true
    }

    @discardableResult
    func deleteComment(_ annotation: PDFAnnotation) -> Bool {
        guard canAnnotate, annotation.page?.document === document else { return false }
        let name = annotation.value(forAnnotationKey: .name) as? String
        let targets = name.flatMap { $0.hasPrefix("gyrus-comment/") ? commentGroups[$0] : nil } ?? [annotation]
        for target in targets { collectComment(target) }
        commentWriter.archive(commentState)
        let ids = Set(targets.compactMap { $0.value(forAnnotationKey: CommentIO.identity) as? String })
        commentState.comments.removeAll { ids.contains($0.id) }
        for target in targets {
            if PDFDrawing.id(of: target) != nil {
                target.removeValue(forAnnotationKey: CommentIO.comment)
            } else {
                target.page?.removeAnnotation(target)
            }
        }
        if let name { commentGroups.removeValue(forKey: name) }
        workspace.commentIndex.removeAll { marker in targets.contains { $0 === marker.annotation } }
        annotationRevision += 1
        autosaveComments()
        return true
    }

    @discardableResult
    func editDrawings(on page: PDFPage, putting drawings: [PDFDrawing] = [],
                      removing ids: Set<UUID> = []) -> Bool {
        guard canAnnotate, page.document === document else { return false }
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
            let previousDrawing = original.flatMap { PDFDrawing.read($0.1) }
            if previousDrawing == drawing { continue }
            guard let annotation = drawing.makeAnnotation(comment: original.flatMap({ PDFMarkup.commentText(in: $0.1) }))
            else { return false }
            changes.append(DrawingChange(index: original?.0 ?? nextIndex, before: original?.1, after: annotation,
                beforeValue: previousDrawing, afterValue: drawing))
            if original == nil { nextIndex += 1 }
        }
        for (index, annotation, id) in originals where ids.contains(id) {
            changes.append(DrawingChange(index: index, before: annotation, after: nil, beforeValue: PDFDrawing.read(annotation)))
        }
        guard !changes.isEmpty else { return false }
        return perform(.drawingAnnotations(page, changes: changes))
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
        if !changes.isEmpty { perform(.drawingAnnotations(page, changes: changes)) }
    }

    func addPageComment(_ text: String, to target: PDFCommentDraftTarget) -> PDFAnnotation? {
        guard canAnnotate, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        switch target {
        case .regions(let targets):
            let id = UUID().uuidString
            let added = targets.compactMap { page, bounds in
                PDFMarkup.makeComment(text, lines: [bounds], id: id).map { PageAnnotation(page: page, annotation: $0) }
            }
            guard !added.isEmpty else { return nil }
            applyCommentAction(.annotations(added: added, removed: []))
            return added.first?.annotation
        case .text(let selection):
            return addComment(text, to: selection)
        case .point(let page, let bounds):
            guard page.document === document else { return nil }
            let annotation = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
            annotation.color = .systemYellow
            annotation.contents = text
            applyCommentAction(.annotations(added: [PageAnnotation(page: page, annotation: annotation)], removed: []))
            return annotation
        case .drawing(let page, let id):
            guard page.document === document,
                  let index = page.annotations.firstIndex(where: { PDFDrawing.id(of: $0) == id }) else { return nil }
            let original = page.annotations[index]
            guard PDFMarkup.commentText(in: original) == nil,
                  let annotation = PDFDrawing.read(original)?.makeAnnotation(comment: text) else { return nil }
            applyCommentAction(.drawingAnnotations(page, changes: [DrawingChange(index: index, before: original, after: annotation)]))
            return annotation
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

    func undo() { restoreHistory(to: historyCursor - 1) }
    func redo() { restoreHistory(to: historyCursor + 1) }

    func restoreHistory(to position: Int) {
        guard !editingBlocked, pendingHistoryEdit == nil, var record = recovery,
              position >= 0, position <= record.history.entries.count,
              !hasUnsubmittedComment, workspace.drawing.textEdit == nil else { return }
        let token = BackgroundActivityRegistry.shared.begin("Restoring history", document: id, priority: 2)
        defer { BackgroundActivityRegistry.shared.end(token) }
        do {
            _ = setVectorDisplayedAnnotations([])
            if position < record.history.cursor {
                for entry in record.history.entries[position..<record.history.cursor].reversed() {
                    guard let operation = entry.operation else { throw HistoryFailure.invalid }
                    try operation.apply(to: document, source: historySource, reverse: true)
                }
            } else {
                for entry in record.history.entries[record.history.cursor..<position] {
                    guard let operation = entry.operation else { throw HistoryFailure.invalid }
                    try operation.apply(to: document, source: historySource)
                }
            }
            record.history.cursor = position
            CommentIO.apply(commentState.comments, to: document)
            commentGroups = [:]
            collectComments()
            workspace.drawing = PDFDrawingSession()
            workspace.comment = nil
            workspace.textSelection = nil
            layoutRevision += 1
            annotationRevision += 1
            recovery = record
            persistRecovery()
        } catch { recoveryError = error.localizedDescription }
    }

    private func collectComments() {
        for index in 0..<document.pageCount {
            for annotation in document.page(at: index)?.annotations ?? [] {
                if annotation.type == "Text" || PDFMarkup.commentText(in: annotation) != nil { collectComment(annotation) }
            }
        }
    }

    private func collectComment(_ annotation: PDFAnnotation) {
        guard let page = annotation.page else { return }
        let drawingHost = PDFDrawing.id(of: annotation).map { "gyrus-drawing-v1/" + $0.uuidString }
        let existingHostID = drawingHost.flatMap { host in commentState.comments.first { $0.host == host }?.id }
        let id = annotation.value(forAnnotationKey: CommentIO.identity) as? String ?? existingHostID ?? UUID().uuidString
        annotation.setValue(id, forAnnotationKey: CommentIO.identity)
        if let name = annotation.value(forAnnotationKey: .name) as? String, name.hasPrefix("gyrus-comment/") {
            if !(commentGroups[name] ?? []).contains(where: { $0 === annotation }) { commentGroups[name, default: []].append(annotation) }
        }
        let text = PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? ""
        if let index = commentState.comments.firstIndex(where: { $0.id == id }) {
            commentState.comments[index].text = text
            return
        }
        let host: String?
        var payload: Data?
        if let drawingID = PDFDrawing.id(of: annotation) {
            let target = "gyrus-drawing-v1/" + drawingID.uuidString
            host = target
            annotation.setValue(target, forAnnotationKey: CommentIO.host)
            let carrier = PDFDocument()
            let sheet = PDFPage()
            sheet.setBounds(page.bounds(for: .mediaBox), for: .mediaBox)
            let fallback = PDFAnnotation(bounds: CGRect(x: annotation.bounds.midX, y: annotation.bounds.midY, width: 18, height: 18), forType: .text, withProperties: nil)
            fallback.contents = text
            fallback.color = .systemYellow
            sheet.addAnnotation(fallback)
            carrier.insert(sheet, at: 0)
            payload = carrier.dataRepresentation()
        } else {
            host = nil
            let carrier = PDFDocument()
            let sheet = PDFPage()
            sheet.setBounds(page.bounds(for: .mediaBox), for: .mediaBox)
            if let copy = annotation.copy() as? PDFAnnotation { sheet.addAnnotation(copy) }
            carrier.insert(sheet, at: 0)
            payload = carrier.dataRepresentation()
        }
        commentState.comments.append(SavedComment(id: id, page: document.index(for: page), host: host, annotationPDF: payload, text: text))
    }

    private func applyCommentAction(_ action: Edit.Action) {
        apply(action)
        switch action {
        case .annotations(let added, _): for item in added { collectComment(item.annotation) }
        case .drawingAnnotations(let page, let changes):
            for change in changes {
                if let annotation = change.after, page.annotations.contains(annotation) { collectComment(annotation) }
            }
        default: break
        }
        autosaveComments()
    }

    var commentDraftStorageURL: URL { commentWriter.url }

    func cancelCommentDraft() {
        guard case .draft = workspace.comment?.content else { return }
        workspace.comment = nil
        workspace.commentDraft = ""
        saveCommentDraft()
    }

    func saveCommentDraft() {
        if case .note = workspace.comment?.content { return }
        if workspace.comment == nil && commentState.draft == nil { return }
        if case .draft(let target) = workspace.comment?.content, !workspace.commentDraft.isEmpty {
            let host: String?
            let textSelection: Bool
            switch target {
            case .drawing(_, let id): host = "gyrus-drawing-v1/" + id.uuidString; textSelection = false
            case .text, .regions: host = nil; textSelection = true
            case .point: host = nil; textSelection = false
            }
            let regions: [CommentDraftRegion]
            if case .text(let selection) = target {
                regions = selection.selectionsByLine().flatMap { line in
                    line.pages.map { CommentDraftRegion(page: document.index(for: $0), bounds: line.bounds(for: $0)) }
                }
            } else { regions = target.regions.map { CommentDraftRegion(page: document.index(for: $0.page), bounds: $0.bounds) } }
            commentState.draft = CommentDraft(text: workspace.commentDraft,
                regions: regions,
                host: host, isTextSelection: textSelection)
        } else {
            if commentState.draft != nil { commentWriter.archive(commentState) }
            commentState.draft = nil
        }
        enqueueComments(materialize: false)
    }

    private func restoreCommentDraft() {
        guard let draft = commentState.draft, let first = draft.regions.first,
              let page = document.page(at: first.page) else { return }
        if let host = draft.host, let id = UUID(uuidString: String(host.dropFirst("gyrus-drawing-v1/".count))) {
            workspace.comment = .draft(.drawing(page, id))
        } else if draft.isTextSelection {
            workspace.comment = .draft(.regions(draft.regions.compactMap { region in document.page(at: region.page).map { ($0, region.bounds) } }))
        } else { workspace.comment = .draft(.point(page, first.bounds)) }
        workspace.commentDraft = draft.text
    }

    func retryCommentAutosave() {
        saveCommentDraft()
        enqueueComments(materialize: true)
    }

    func autosaveComments() {
        commentState.draft = nil
        enqueueComments(materialize: true)
    }

    private func enqueueComments(materialize: Bool) {
        commentState.file = recentFile
        guard !recoveryDiscarded else { return }
        commentRevision += 1
        if commentActivity == nil { commentActivity = BackgroundActivityRegistry.shared.begin(materialize ? "Saving comments" : "Saving draft", document: id) }
        let revision = commentRevision
        let generation = commentGeneration
        let target: URL? = requiresRecoverySaveAs ? nil : (capabilities.isImage ? imagePackageURL?.appendingPathComponent("annotations.pdf") : recentFile.url)
        if materialize { commentWriteInFlight = true; commentMaterializationRevision = revision }
        commentWriter.enqueue(CommentAutosave.Request(revision: revision, state: commentState,
            target: target, baseline: savedData, image: imagePayload, file: recentFile, completion: { [weak self] revision, result in
                guard let self, self.commentGeneration == generation else { return }
                switch result {
                case .success(let data):
                    if let data {
                        self.savedData = data
                        self.savedVersion = FileVersion(url: self.recentFile.url)
                        self.packageVersion = self.imagePackageURL.flatMap { FileVersion(url: $0.appendingPathComponent("annotations.pdf")) }
                        self.searchIndex = PDFSearchIndex(data: data)
                    }
                    self.commentCompletedRevision = max(self.commentCompletedRevision, revision)
                    if revision == self.commentMaterializationRevision {
                        self.commentWriteInFlight = false
                        self.commentSaveError = nil
                    } else if revision == self.commentRevision && !self.commentWriteInFlight { self.commentSaveError = nil }
                    if !self.commentWriteInFlight && self.commentCompletedRevision >= self.commentRevision { self.endCommentActivity() }
                case .failure(let error):
                    self.commentSaveError = "Comments could not be saved: \(error.localizedDescription)"
                    if revision >= self.commentMaterializationRevision { self.commentWriteInFlight = false }
                    self.endCommentActivity()
                }
            }), materialize: materialize)
    }

    private func endCommentActivity() {
        if let commentActivity { BackgroundActivityRegistry.shared.end(commentActivity); self.commentActivity = nil }
    }

    func flushCommentsAsync() async throws {
        defer { endCommentActivity() }
        let error = await commentWriter.flushAsync()
        commentGeneration += 1
        commentCompletedRevision = commentRevision
        commentWriteInFlight = false
        if let error { commentSaveError = "Comments could not be saved: " + error; throw HistoryFailure.storage(error) }
        let currentTarget = capabilities.isImage ? imagePackageURL?.appendingPathComponent("annotations.pdf") : recentFile.url
        if let (data, target) = await commentWriter.latestWrite(), ImageDocumentIO.sameFile(target, currentTarget) {
            savedData = data
            savedVersion = FileVersion(url: recentFile.url)
            packageVersion = imagePackageURL.flatMap { FileVersion(url: $0.appendingPathComponent("annotations.pdf")) }
        }
        commentSaveError = nil
    }

    func captureDraftRecovery() {
        guard !recoveryDiscarded else { return }
        saveCommentDraft()
        guard workspace.drawing.textEdit != nil || recovery != nil else { return }
        if recovery == nil {
            let baseline = savedData
            let state = UUID().uuidString
            recovery = RecoveryRecord(version: 2, file: recentFile, history: DocumentHistory(sourceBaseline: baseline, baseline: baseline,
                savedDigest: state, baselineDigest: state), readingState: readingState,
                imageSource: imagePayload?.source, imageMetadata: imagePayload?.metadata)
        }
        if let edit = workspace.drawing.textEdit {
            var drawing = edit.drawing
            drawing.text = workspace.drawing.textDraft
            recovery?.draftDrawing = drawing
            recovery?.draftDrawingPage = document.index(for: edit.page)
            recovery?.draftDrawingIsNew = edit.isNew
        } else { recovery?.draftDrawing = nil }
        recovery?.commentRegions = nil
        if case .draft(.regions(let targets)) = workspace.comment?.content {
            recovery?.commentRegions = targets.map { RecoveryCommentRegion(page: document.index(for: $0.0), bounds: $0.1) }
        }
        if case .draft(.text(let selection)) = workspace.comment?.content {
            recovery?.commentRegions = selection.selectionsByLine().flatMap { line in
                line.pages.map { RecoveryCommentRegion(page: document.index(for: $0), bounds: line.bounds(for: $0)) }
            }
        }
        if let comment = workspace.comment, let region = comment.anchor.regions.first {
            recovery?.commentPage = document.index(for: region.page)
            recovery?.commentBounds = region.bounds
            if case .note(let annotation) = comment.content {
                recovery?.commentAnnotationIndex = region.page.annotations.firstIndex(of: annotation)
            } else { recovery?.commentAnnotationIndex = nil }
        } else { recovery?.commentPage = nil }
        persistRecovery()
    }

    func installRecoveredHistory(_ input: RecoveryRecord) async throws {
        let token = BackgroundActivityRegistry.shared.begin("Converting history", document: id, blocksEditing: true, priority: 3)
        defer { BackgroundActivityRegistry.shared.end(token) }
        await waitForHistory()
        let record = try await Task.detached { () throws -> RecoveryRecord in
            var value = input
            value.history = try HistoryCodec.migrate(value.history)
            value.version = 2
            return value
        }.value
        recovery = record
        nextJournalRevision = record.journalRevision ?? 0
        historySource = PDFDocument(data: record.history.sourceBaseline ?? record.history.baseline)
        if let source = historySource { HistoryCodec.tag(source) }
        restoreDrafts()
        persistRecovery()
        try await flushHistory()
    }

    func restoreDrafts() {
        guard let record = recovery else { return }
        let storedComments = record.commentStorageURL.flatMap { url in
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(CommentState.self, from: $0) }
        }
        if let comments = storedComments ?? record.independentComments {
            commentState = comments
            CommentIO.apply(comments.comments, to: document)
            commentGroups = [:]
            collectComments()
            restoreCommentDraft()
            recovery?.independentComments = nil
            enqueueComments(materialize: false)
        }
        if let drawing = record.draftDrawing, let index = record.draftDrawingPage,
           let page = document.page(at: index) {
            workspace.drawing.enabled = true
            let original = page.annotations.compactMap(PDFDrawing.read).first { $0.id == drawing.id } ?? drawing
            workspace.drawing.textEdit = PDFDrawingSession.TextEdit(page: page, drawing: original, isNew: record.draftDrawingIsNew ?? false)
            workspace.drawing.textDraft = drawing.text
        }
        if let index = record.commentPage, let page = document.page(at: index), let bounds = record.commentBounds {
            if let slot = record.commentAnnotationIndex, page.annotations.indices.contains(slot) {
                workspace.comment = .note(page.annotations[slot], page: page, bounds: bounds)
            } else if let host = record.commentDraftHost,
                      let id = UUID(uuidString: String(host.dropFirst("gyrus-drawing-v1/".count))) {
                workspace.comment = .draft(.drawing(page, id))
            } else if let regions = record.commentRegions {
                let targets = regions.compactMap { region -> (PDFPage, CGRect)? in
                    document.page(at: region.page).map { ($0, region.bounds) }
                }
                workspace.comment = .draft(.regions(targets))
            } else { workspace.comment = .draft(.point(page, bounds)) }
            workspace.commentDraft = record.commentDraft
        }
    }

    func commitPendingDrafts() -> Bool {
        finishDrawingText()
        guard workspace.drawing.textEdit == nil && !showsHistoryBranchWarning else { return false }
        guard hasUnsubmittedComment, let comment = workspace.comment else { return true }
        guard !workspace.commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch comment.content {
        case .draft(let target):
            guard addPageComment(workspace.commentDraft, to: target) != nil else { return false }
        case .note(let annotation):
            _ = updateComment(annotation, text: workspace.commentDraft)
        }
        workspace.comment = nil
        workspace.commentDraft = ""
        captureDraftRecovery()
        return true
    }

    func persistRecovery(clean: Bool = false) {
        guard !recoveryDiscarded, var record = recovery else { return }
        record.version = 2
        record.readingState = readingState
        record.commentStorageURL = commentWriter.url
        record.updatedAt = Date()
        record.needsRecovery = !clean && (hasChanges || hasUnsubmittedComment)
        record.commentDraft = workspace.commentDraft
        do { try record.history.trim(historyLimit) } catch { recoveryError = error.localizedDescription; return }
        recovery = record
        enqueueHistory(record)
    }

    private func enqueueHistory(_ snapshot: RecoveryRecord) {
        if pendingHistoryWrites >= 1024 || pendingHistoryBytes >= 64 * 1024 * 1024 {
            // Mutations are already suspended. Coalesce only subsequent metadata updates.
            deferredHistoryMetadata = snapshot
            return
        }
        var record = snapshot
        nextJournalRevision += 1
        record.journalRevision = nextJournalRevision
        recovery?.journalRevision = nextJournalRevision
        let predecessor = journalTail
        let generation = historyGeneration
        let cost = record.history.entries.last?.operation?.estimatedBytes ?? 128
        pendingHistoryWrites += 1
        pendingHistoryBytes += cost
        if editingBlocked && backlogActivity == nil && !historyLoading {
            backlogActivity = BackgroundActivityRegistry.shared.begin("Waiting for storage", document: id, blocksEditing: true, priority: 3)
        }
        let token = BackgroundActivityRegistry.shared.begin("Saving history", document: id)
        journalTail = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { BackgroundActivityRegistry.shared.end(token); return }
            defer {
                self.pendingHistoryWrites -= 1
                self.pendingHistoryBytes -= cost
                BackgroundActivityRegistry.shared.end(token)
                if self.pendingHistoryWrites < 1024 && self.pendingHistoryBytes < 64 * 1024 * 1024, let activity = self.backlogActivity {
                    BackgroundActivityRegistry.shared.end(activity); self.backlogActivity = nil
                }
                if let latest = self.deferredHistoryMetadata, generation == self.historyGeneration {
                    self.deferredHistoryMetadata = nil
                    self.enqueueHistory(latest)
                }
            }
            guard generation == self.historyGeneration else { return }
            do {
                let acknowledgement = try await self.journal.save(record, generation: generation)
                guard acknowledgement.session == record.id, acknowledgement.generation == self.historyGeneration,
                      acknowledgement.durableRevision >= (record.journalRevision ?? 0) else { return }
                self.journalFailure = nil; self.recoveryError = nil
            }
            catch {
                guard generation == self.historyGeneration else { return }
                self.journalFailure = error.localizedDescription; self.recoveryError = "Recovery unavailable: \(error.localizedDescription)" }
        }
    }

    private func historyMatchesSource(_ record: RecoveryRecord, data: Data) async -> Bool {
        let writer = commentWriter!
        return await Task.detached {
            (record.sourceDigest ?? record.history.savedDigest) == ImageDocumentIO.digest(data) || writer.recognizes(data)
        }.value
    }

    func retryHistoryPersistence() {
        if !historyLoadFailed { persistRecovery(); return }
        historyLoadFailed = false; historyLoading = true
        let token = BackgroundActivityRegistry.shared.begin("Converting history", document: id, blocksEditing: true)
        historyLoadTask = Task { @MainActor in
            defer { historyLoading = false; BackgroundActivityRegistry.shared.end(token) }
            do {
                if let record = try await journal.load(imagePackageURL ?? recentFile.url),
                   await historyMatchesSource(record, data: savedData) {
                    try await journal.save(record)
                    recovery = record
                    nextJournalRevision = record.journalRevision ?? 0
                    historySource = PDFDocument(data: record.history.sourceBaseline ?? record.history.baseline)
                    if let source = historySource { HistoryCodec.tag(source) }
                }
                recoveryError = nil
            } catch { historyLoadFailed = true; recoveryError = error.localizedDescription }
        }
    }

    func waitForHistory() async { await historyLoadTask?.value }

    func flushHistory() async throws {
        await historyLoadTask?.value
        await historyControlTask?.value
        try await flushJournal()
    }

    private func flushJournal() async throws {
        await historyLoadTask?.value
        while let tail = journalTail {
            let revision = nextJournalRevision
            await tail.value
            if revision == nextJournalRevision && deferredHistoryMetadata == nil { break }
        }
        if let journalFailure { throw HistoryFailure.storage(journalFailure) }
    }

    private func requestCheckpoint() {
        if checkpointRunning { checkpointNeeded = true; return }
        checkpointTask?.cancel()
        guard editsSinceCheckpoint >= 64 || bytesSinceCheckpoint >= 8 * 1024 * 1024 else { return }
        let generation = historyGeneration
        let checkpointEpoch = checkpointGeneration
        checkpointTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, generation == self.historyGeneration, checkpointEpoch == self.checkpointGeneration, let captured = self.recovery else { return }
            self.checkpointRunning = true
            self.checkpointNeeded = false
            defer {
                self.checkpointRunning = false
                if self.checkpointNeeded { self.requestCheckpoint() }
            }
            let capturedEdits = self.editsSinceCheckpoint
            let capturedBytes = self.bytesSinceCheckpoint
            let count = captured.history.retired?.count ?? 0
            let token = BackgroundActivityRegistry.shared.begin("Updating recovery", document: self.id, priority: -1)
            defer { BackgroundActivityRegistry.shared.end(token) }
            do {
                var floor = captured.history
                if count > 0 { floor.entries = []; floor.cursor = 0 }
                let data = try await self.journal.materialize(floor)
                guard generation == self.historyGeneration, checkpointEpoch == self.checkpointGeneration, var current = self.recovery,
                      Array((current.history.retired ?? []).prefix(count).map(\.id)) == (captured.history.retired ?? []).map(\.id) else { return }
                if count > 0 {
                    current.history.sourceBaseline = current.history.sourceBaseline ?? current.history.baseline
                    current.history.baseline = data
                    current.history.retired = Array((current.history.retired ?? []).dropFirst(count))
                    current.history.baselineID = UUID()
                } else {
                    current.history.checkpointData = data
                    current.history.checkpointState = captured.history.currentDigest
                }
                self.recovery = current
                self.enqueueHistory(current)
                await self.journalTail?.value
                self.editsSinceCheckpoint = max(0, self.editsSinceCheckpoint - capturedEdits)
                self.bytesSinceCheckpoint = max(0, self.bytesSinceCheckpoint - capturedBytes)
            } catch { self.recoveryError = "Recovery checkpoint failed: \(error.localizedDescription)" }
        }
    }

    func finishDrawingText() {
        let session = workspace.drawing
        guard let edit = session.textEdit else { return }
        var drawing = edit.drawing
        drawing.text = session.textDraft
        if drawing.kind != .note, edit.isNew || drawing.text != edit.drawing.text {
            let bounds = drawing.bounds
            let size = drawing.inlineTextSize(drawing.text, growsHorizontally: edit.isNew)
            drawing.points = [CGPoint(x: bounds.minX, y: bounds.maxY - size.height),
                              CGPoint(x: bounds.minX + size.width, y: bounds.maxY)]
        }
        guard editDrawings(on: edit.page, putting: [drawing]) || drawing == edit.drawing ||
            edit.page.annotations.contains(where: { PDFDrawing.read($0) == drawing }) else { return }
        session.finishPlacement(of: drawing.kind)
        if session.tool == .select { session.select([drawing], on: edit.page) }
        session.textEdit = nil
        session.textDraft = ""
        session.textFrame = nil
        session.focusCanvas = UUID()
        recovery?.draftDrawing = nil
        recovery?.draftDrawingPage = nil
        recovery?.draftDrawingIsNew = nil
        persistRecovery()
    }

    func saveAsync() async throws {
        finishDrawingText()
        guard !showsHistoryBranchWarning && workspace.drawing.textEdit == nil else { return }
        if needsImageSaveLocation { throw ImageDocumentIO.failure("Choose Save As to save this image document.") }
        try await writeAsync(to: imagePackageURL ?? recentFile.resolveURL(), checkOriginal: true)
    }

    func writeAsync(to url: URL, checkOriginal: Bool = false) async throws {
        guard !sourceSaveInFlight else { throw HistoryFailure.storage("A document save is already in progress.") }
        if capabilities.isImage && !ImageDocumentIO.isPackage(url) {
            throw ImageDocumentIO.failure("Save editable image annotations as a .gyrusimage document.")
        }
        guard commitPendingDrafts(), workspace.drawing.textEdit == nil, !showsHistoryBranchWarning else { return }
        sourceSaveInFlight = true
        defer { sourceSaveInFlight = false }
        let token = BackgroundActivityRegistry.shared.begin("Saving document", document: id, priority: 3)
        defer { BackgroundActivityRegistry.shared.end(token) }
        let sameDestination = ImageDocumentIO.sameFile(url, imagePackageURL ?? recentFile.url)
        let protectionUnavailable = journalFailure != nil || pendingHistoryWrites >= 1024 || pendingHistoryBytes >= 64 * 1024 * 1024
        var journalAvailable = sameDestination || !protectionUnavailable
        do {
            if journalAvailable { try await flushCommentsAsync(); try await flushHistory() }
        } catch {
            // Save As remains an escape hatch when the local recovery volume is unavailable.
            guard !sameDestination, recovery != nil, !historyLoadFailed else { throw error }
            journalAvailable = false
        }
        if recovery == nil {
            let state = UUID().uuidString
            recovery = RecoveryRecord(version: 2, file: recentFile,
                history: DocumentHistory(sourceBaseline: savedData, baseline: savedData, savedDigest: state, baselineDigest: state),
                readingState: readingState, imageSource: imagePayload?.source, imageMetadata: imagePayload?.metadata)
        }
        guard let captured = recovery else { throw HistoryFailure.invalid }
        let oldData = savedData
        let preserveOriginalHistory = !requiresRecoverySaveAs
        let previousCommentWriter = sameDestination ? nil : commentWriter
        if journalAvailable {
            do { try await journal.save(captured) }
            catch { guard !sameDestination else { throw error }; journalAvailable = false }
        }
        let data = try await journal.writeSource(record: captured, target: url,
            expected: checkOriginal || sameDestination ? savedData : nil,
            comments: commentState, commentURL: commentWriter.url, image: imagePayload, requiresIntent: journalAvailable)
        let digest = await Task.detached { ImageDocumentIO.digest(data) }.value
        savedData = data
        savedVersion = FileVersion(url: url)
        observedDiskVersion = nil; deferredDiskVersion = nil
        if capabilities.isImage {
            imagePackageURL = url
            packageVersion = FileVersion(url: url.appendingPathComponent("annotations.pdf"))
            if let sourceImageURL { ImageCompanions.record(source: sourceImageURL, package: url) }
        }
        recovery?.history.savedDigest = captured.history.currentDigest ?? captured.history.savedDigest
        recovery?.sourceDigest = digest
        recovery?.file = RecentDocument(url: url)
        recentFile = RecentDocument(url: url)
        BackgroundActivityRegistry.shared.name(document: id, filename: filename)
        requiresRecoverySaveAs = false
        if previousCommentWriter != nil {
            // Swap paths before yielding so future comment changes always use the new ordered writer.
            commentGeneration += 1
            commentWriter = CommentAutosave(root: recoveryStore.root, file: url)
            enqueueComments(materialize: true)
        }
        readingState.store(for: url)
        persistRecovery()
        if journalAvailable {
            do { try await flushHistory() }
            catch { guard !sameDestination else { throw error }; journalAvailable = false }
        }
        if journalAvailable && preserveOriginalHistory && !sameDestination && !captured.file.url.path.isEmpty {
            var previous = captured
            previous.id = UUID()
            if let saved = previous.history.savedPosition { previous.history.cursor = saved }
            else {
                previous.history = DocumentHistory(baseline: oldData, savedDigest: UUID().uuidString)
                previous.history.baselineDigest = previous.history.savedDigest
            }
            previous.needsRecovery = false
            previous.sourceDigest = await Task.detached { ImageDocumentIO.digest(oldData) }.value
            try await journal.save(previous)
        }
        if let previousCommentWriter, let failure = await previousCommentWriter.flushAsync() {
            commentSaveError = "Comments in the previous file could not be saved: " + failure
        }
        if !journalAvailable {
            recoveryError = "The document was saved. Local recovery could not be completed; free storage and choose Retry."
        }
    }

    func discardRecoveryAsync() async throws {
        let token = BackgroundActivityRegistry.shared.begin("Updating recovery", document: id, blocksEditing: true)
        defer { BackgroundActivityRegistry.shared.end(token) }
        checkpointGeneration = UUID(); checkpointTask?.cancel()
        saveCommentDraft()
        captureDraftRecovery()
        try await flushCommentsAsync()
        try await flushHistory()
        guard var record = recovery else { cancelCommentDraft(); try await flushCommentsAsync(); return }
        recoveryDiscarded = true
        var completed = false
        defer { if !completed { recoveryDiscarded = false } }
        record.discardedAt = Date()
        try await journal.save(record)
        await journal.close(record.id)
        let root = recoveryStore.root
        try await Task.detached {
            let from = root.appendingPathComponent(record.id.uuidString)
            let trash = root.appendingPathComponent("Trash")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: from, to: trash.appendingPathComponent(record.id.uuidString))
        }.value
        historyGeneration = UUID()
        workspace.comment = nil; workspace.commentDraft = ""
        recoveryDiscarded = false
        saveCommentDraft()
        try await flushCommentsAsync()
        recovery = nil; recoveryDiscarded = true; completed = true
    }

    func prepareToClose() async throws {
        checkpointGeneration = UUID()
        checkpointTask?.cancel()
        let token = BackgroundActivityRegistry.shared.begin("Finishing saves", document: id, priority: 4)
        defer { BackgroundActivityRegistry.shared.end(token) }
        saveCommentDraft()
        try await flushCommentsAsync()
        if historyLoadFailed && !hasChanges && !hasUnsubmittedComment { return }
        persistRecovery(clean: !hasChanges && !hasUnsubmittedComment)
        try await flushHistory()
        if let id = recovery?.id { await journal.close(id) }
        try Task.checkCancellation()
    }

    func exportImageAsync(to url: URL, asPDF: Bool) async throws {
        guard imagePayload != nil, commitPendingDrafts() else { return }
        let token = BackgroundActivityRegistry.shared.begin("Exporting document", document: id, priority: 2)
        defer { BackgroundActivityRegistry.shared.end(token) }
        try await flushHistory()
        let history = recovery?.history ?? DocumentHistory(baseline: savedData, savedDigest: UUID().uuidString)
        try await journal.export(history, comments: commentState, to: url, asPDF: asPDF)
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

    func clearHistory() {
        guard !editingBlocked, pendingHistoryEdit == nil else { return }
        captureDraftRecovery()
        guard let captured = recovery else { return }
        let token = BackgroundActivityRegistry.shared.begin("Updating history", document: id, blocksEditing: true, priority: 3)
        checkpointGeneration = UUID()
        checkpointTask?.cancel()
        historyControlTask = Task { @MainActor in
            defer { BackgroundActivityRegistry.shared.end(token) }
            do {
                try await flushJournal()
                let baseline = try await journal.materialize(captured.history)
                var record = captured
                record.history = DocumentHistory(lastSequence: captured.history.lastSequence,
                    sourceBaseline: captured.history.sourceBaseline ?? captured.history.baseline,
                    baseline: baseline, savedDigest: captured.history.savedDigest, baselineDigest: captured.history.currentDigest)
                record.needsRecovery = hasChanges || hasUnsubmittedComment
                nextJournalRevision += 1; record.journalRevision = nextJournalRevision
                record.history.baselineID = UUID()
                try await journal.save(record, destructive: true)
                historyGeneration = UUID()
                recovery = record
                recoveryError = nil
            } catch { recoveryError = "History could not be cleared: \(error.localizedDescription)" }
        }
    }

    func cancelHistoryBranchEdit() {
        pendingHistoryEdit = nil
        pendingHistoryDocument = nil
        pendingHistoryCursor = nil
        pendingHistoryTip = nil
        showsHistoryBranchWarning = false
    }

    func proceedWithHistoryBranchEdit() {
        guard let action = pendingHistoryEdit, var record = recovery,
              pendingHistoryDocument == ObjectIdentifier(document), pendingHistoryCursor == record.history.cursor,
              pendingHistoryTip == record.history.entries.last?.id else { cancelHistoryBranchEdit(); return }
        let token = BackgroundActivityRegistry.shared.begin("Updating history", document: id, blocksEditing: true, priority: 3)
        checkpointGeneration = UUID()
        checkpointTask?.cancel()
        historyControlTask = Task { @MainActor in
            do {
                try await flushJournal()
                let operation = portableOperation(action)
                let entry = historyEntry(action, operation: operation, history: record.history)
                record.history.entries = Array(record.history.entries.prefix(record.history.cursor)) + [entry]
                record.history.cursor += 1
                record.history.lastSequence = entry.sequence
                record.history.checkpointData = nil; record.history.checkpointState = nil
                record.needsRecovery = true
                nextJournalRevision += 1; record.journalRevision = nextJournalRevision
                record.history.baselineID = UUID()
                // The new operation and removal of the future branch share one durable transaction.
                try await journal.save(record, destructive: true)
                historyGeneration = UUID()
                recovery = record
                _ = setVectorDisplayedAnnotations([])
                try operation.apply(to: document, source: historySource)
                CommentIO.apply(commentState.comments, to: document)
                commentGroups = [:]; collectComments()
                layoutRevision += 1; annotationRevision += 1
                editsSinceCheckpoint += 1; bytesSinceCheckpoint += operation.estimatedBytes
                cancelHistoryBranchEdit()
                BackgroundActivityRegistry.shared.end(token)
                if workspace.drawing.textEdit != nil { finishDrawingText() }
                requestCheckpoint()
            } catch {
                recoveryError = "Later history could not be deleted: \(error.localizedDescription)"
                cancelHistoryBranchEdit()
                BackgroundActivityRegistry.shared.end(token)
            }
        }
    }

    @discardableResult
    private func perform(_ action: Edit.Action) -> Bool {
        if let history = recovery?.history, history.cursor < history.entries.count {
            if pendingHistoryEdit == nil {
                pendingHistoryEdit = action
                pendingHistoryDocument = ObjectIdentifier(document)
                pendingHistoryCursor = history.cursor
                pendingHistoryTip = history.entries.last?.id
                showsHistoryBranchWarning = true
            }
            return false
        }
        guard !editingBlocked else { return false }
        if recovery == nil {
            let state = UUID().uuidString
            recovery = RecoveryRecord(version: 2, file: recentFile,
                history: DocumentHistory(sourceBaseline: savedData, baseline: savedData, savedDigest: state, baselineDigest: state),
                readingState: readingState, sourceDigest: nil, imageSource: imagePayload?.source, imageMetadata: imagePayload?.metadata)
        }
        var operation = portableOperation(action)
        apply(action)
        operation.changes = operation.changes.map { change in
            let index = document.page(at: change.page)?.annotations.filter { !HistoryCodec.isComment($0) }.firstIndex { HistoryCodec.identity($0) == change.id }
            return HistoryOperation.Change(page: change.page, id: change.id, before: change.before, after: change.after,
                beforeIndex: change.beforeIndex, afterIndex: change.after == nil ? nil : index)
        }
        let entry = historyEntry(action, operation: operation, history: recovery!.history)
        recovery?.history.lastSequence = entry.sequence
        recovery?.history.entries.append(entry)
        recovery?.history.cursor += 1
        editsSinceCheckpoint += 1; bytesSinceCheckpoint += operation.estimatedBytes
        persistRecovery()
        requestCheckpoint()
        return true
    }

    private func historyEntry(_ action: Edit.Action, operation: HistoryOperation, history: DocumentHistory) -> HistoryAction {
        let title: String
        switch action {
        case .rotation: title = "Rotation"
        case .commentText: title = "Comment"
        case .annotations: title = "Annotation"
        case .drawingAnnotations(_, let changes):
            switch changes.first.flatMap({ $0.afterValue ?? $0.beforeValue ?? ($0.after ?? $0.before).flatMap(PDFDrawing.read) })?.kind {
            case .text: title = "Text"
            case .note: title = "Note"
            case .signature: title = "Signature"
            default: title = "Annotation"
            }
        }
        return HistoryAction(title: title, page: operation.affectedPages.first.map { $0 + 1 } ?? readingState.page,
            date: Date(), operation: operation, beforeState: history.currentDigest,
            sequence: (history.lastSequence ?? history.entries.last?.sequence ?? history.entries.count) + 1,
            resultDigest: UUID().uuidString)
    }

    private func portableOperation(_ action: Edit.Action) -> HistoryOperation {
        var result = HistoryOperation()
        func change(page: PDFPage, before: PDFAnnotation?, after: PDFAnnotation?, beforeValue: PDFDrawing? = nil, afterValue: PDFDrawing? = nil) -> HistoryOperation.Change {
            let annotation = before ?? after!
            var id = HistoryCodec.identity(annotation)
            if id.isEmpty { id = UUID().uuidString }
            before?.setValue(id, forAnnotationKey: HistoryCodec.identityKey)
            after?.setValue(id, forAnnotationKey: HistoryCodec.identityKey)
            let index = page.annotations.filter { !HistoryCodec.isComment($0) }.firstIndex { $0 === before }
            func snapshot(_ annotation: PDFAnnotation) -> AnnotationSnapshot {
                if let beforeValue { return .drawing(beforeValue) }
                if PDFDrawing.id(of: annotation) == nil,
                   let ordinal = historySource.page(at: document.index(for: page))?.annotations.firstIndex(where: { HistoryCodec.identity($0) == id }) {
                    return .source(page: document.index(for: page), ordinal: ordinal)
                }
                return HistoryCodec.snapshot(annotation)
            }
            return .init(page: document.index(for: page), id: id, before: before.map(snapshot), after: after.map { afterValue.map(AnnotationSnapshot.drawing) ?? HistoryCodec.snapshot($0) }, beforeIndex: index, afterIndex: nil)
        }
        switch action {
        case .rotation(let page, let before, let after): result.rotations = [.init(page: document.index(for: page), before: before, after: after)]
        case .annotations(let added, let removed):
            result.changes = removed.map { change(page: $0.page, before: $0.annotation, after: nil) } + added.map { change(page: $0.page, before: nil, after: $0.annotation) }
        case .drawingAnnotations(let page, let changes):
            let before = changes.compactMap(\.before), after = changes.compactMap(\.after)
            let ids = Set((before + after).map(HistoryCodec.identity))
            result.changes = ids.map { id in
                change(page: page, before: before.first { HistoryCodec.identity($0) == id },
                    after: after.first { HistoryCodec.identity($0) == id },
                    beforeValue: changes.first { $0.before.map(HistoryCodec.identity) == id }?.beforeValue,
                    afterValue: changes.first { $0.after.map(HistoryCodec.identity) == id }?.afterValue)
            }
        case .commentText: break // Comments use their independent autosave store.
        }
        result.changes = result.changes.map { change in
            guard let page = document.page(at: change.page) else { return change }
            let next: [PDFAnnotation]
            switch action {
            case .annotations(let added, let removed):
                let removedIDs = Set(removed.filter { $0.page === page }.map { ObjectIdentifier($0.annotation) })
                next = page.annotations.filter { !removedIDs.contains(ObjectIdentifier($0)) } + added.filter { $0.page === page }.map(\.annotation)
            case .drawingAnnotations(_, let changes): next = drawingResult(changes, on: page)
            default: next = page.annotations
            }
            let index = next.filter { !HistoryCodec.isComment($0) }.firstIndex { HistoryCodec.identity($0) == change.id }
            return .init(page: change.page, id: change.id, before: change.before, after: change.after,
                beforeIndex: change.beforeIndex, afterIndex: change.after == nil ? nil : index)
        }
        return result
    }

    private func apply(_ action: Edit.Action, undoing: Bool = false) {
        switch action {
        case .rotation(let page, let before, let after):
            page.rotation = undoing ? before : after
            layoutRevision += 1
        case .commentText(let targets, let before, let after):
            for (index, annotation) in targets.enumerated() {
                PDFMarkup.setCommentText(undoing ? before[index] : after, on: annotation)
            }
            annotationRevision += 1
        case .annotations(let added, let removed):
            for item in undoing ? added : removed {
                item.page.removeAnnotation(item.annotation)
            }
            for item in undoing ? removed : added {
                item.page.addAnnotation(item.annotation)
            }
            annotationRevision += 1
        case .drawingAnnotations(let page, let changes):
            applyDrawingChanges(changes, on: page, undoing: undoing)
            annotationRevision += 1
        }
    }

    private func drawingResult(_ changes: [DrawingChange], on page: PDFPage, undoing: Bool = false) -> [PDFAnnotation] {
        guard let firstIndex = changes.map(\.index).min() else { return page.annotations }
        let current = page.annotations
        let suffix = Array(current.dropFirst(firstIndex))
        let removed = Set(changes.compactMap { undoing ? $0.after : $0.before }.map(ObjectIdentifier.init))
        let inserted = changes.sorted { $0.index < $1.index }
        // Appending is the PDFKit insertion API. Rebuild only the affected suffix in its original order.
        var next = suffix.filter { !removed.contains(ObjectIdentifier($0)) }
        var deletedBefore = 0
        for change in inserted {
            if let annotation = undoing ? change.before : change.after {
                let offset = change.index - firstIndex - (undoing ? 0 : deletedBefore)
                next.insert(annotation, at: min(offset, next.count))
            } else if !undoing {
                deletedBefore += 1
            }
        }
        return Array(current.prefix(firstIndex)) + next
    }

    private func applyDrawingChanges(_ changes: [DrawingChange], on page: PDFPage, undoing: Bool) {
        guard let firstIndex = changes.map(\.index).min() else { return }
        let next = drawingResult(changes, on: page, undoing: undoing)
        page.annotations.dropFirst(firstIndex).forEach(page.removeAnnotation)
        next.dropFirst(firstIndex).forEach(page.addAnnotation)
    }

    private struct DrawingChange {
        let index: Int
        let before: PDFAnnotation?
        let after: PDFAnnotation?
        var beforeValue: PDFDrawing? = nil
        var afterValue: PDFDrawing? = nil
    }

    private struct Edit {
        enum Action {
            case rotation(page: PDFPage, before: Int, after: Int)
            case commentText([PDFAnnotation], before: [String], after: String)
            case annotations(added: [PageAnnotation], removed: [PageAnnotation])
            case drawingAnnotations(PDFPage, changes: [DrawingChange])
        }

        let id = UUID()
        let action: Action
    }

    private struct PageAnnotation {
        let page: PDFPage
        let annotation: PDFAnnotation
    }

    private nonisolated struct FileVersion: Equatable, Sendable {
        let fileNumber: NSNumber
        let modified: Date
        let size: NSNumber

        init?(url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileNumber = attributes[.systemFileNumber] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { return nil }
            self.fileNumber = fileNumber
            self.modified = modified
            self.size = size
        }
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

}
