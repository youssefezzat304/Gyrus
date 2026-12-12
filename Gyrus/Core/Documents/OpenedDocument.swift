import PDFKit
import SwiftUI

@Observable
@MainActor final class OpenedDocument: Identifiable {
    let id = UUID()
    let recoveryStore: RecoveryStore
    @ObservationIgnored private var journal: HistoryJournal!
    @ObservationIgnored private var historyLoadTask: Task<Void, Never>?
    @ObservationIgnored private var journalTail: Task<Void, Never>?
    @ObservationIgnored private var historyBarriers: [UUID: (Int, CheckedContinuation<Void, Error>)] = [:]
    @ObservationIgnored private var historyControlTask: Task<Void, Never>?
    @ObservationIgnored private var commentActivity: UUID?
    @ObservationIgnored private var checkpointTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    private var snapshotPending = false
    private var snapshotSuspended = false
    @ObservationIgnored private var historySource: PDFDocument!
    private var nextJournalRevision = 0
    private var recoverySessionID = UUID()
    private var historyGeneration = UUID()
    private var checkpointGeneration = UUID()
    private var sourceSaveInFlight = false
    @ObservationIgnored private var ordinarySave: Task<Void, Error>?
    @ObservationIgnored private var pendingOrdinarySave: Task<Void, Error>?
    @ObservationIgnored private var pendingJournalSnapshot: RecoveryRecord?
    private var durableJournalRevision = 0
    private var pendingHistoryWrites = 0
    private var pendingHistoryBytes = 0
    private let historyAdmission = HistoryAdmission()
    private var checkpointRunning = false
    private var checkpointNeeded = false
    private var checkpointRequestedAt: ContinuousClock.Instant?
    private var editsSinceCheckpoint = 0
    private var bytesSinceCheckpoint = 0
    private var historyLoading = true
    private var historyLoadFailed = false
    private var backlogActivity: UUID?
    private var mutationRestrictions: Set<UUID> = []
    private var storageBackpressured: Bool { pendingHistoryWrites >= 1024 || pendingHistoryBytes >= 64 * 1024 * 1024 }
    private var transitioning: Bool { historyLoading || !mutationRestrictions.isEmpty }
    var editingBlocked: Bool { transitioning || storageBackpressured }

    private func restrictMutations() -> UUID {
        let token = UUID()
        mutationRestrictions.insert(token)
        return token
    }

    func beginClosing() -> UUID {
        if !editingBlocked { finishDrawingText() }
        return restrictMutations()
    }

    func endClosing(_ restriction: UUID) { mutationRestrictions.remove(restriction) }

    @ObservationIgnored private var commentWriter: CommentAutosave!
    private var commentState = CommentState(comments: [], draft: nil)
    private var commentGeneration = 0
    private var commentRevision = 0
    private var commentCompletedRevision = 0
    private var commentContentRevision = 0
    private var savedCommentRevision = 0
    private var sourceFingerprint: String?
    var saveWarning: String?
    var hasSaveableChanges: Bool { hasChanges || commentContentRevision != savedCommentRevision }
    @ObservationIgnored private var commentGroups: [String: [PDFAnnotation]] = [:]
    var commentSaveError: String?
    var commentSaveStatus: String {
        if let commentSaveError { return commentSaveError }
        if commentCompletedRevision < commentRevision { return "Saving comments…" }
        if commentState.draft != nil { return "Draft saved" }
        return commentContentRevision == savedCommentRevision ? "Comments saved" : "Comments saved locally"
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
        deferredDiskVersion != nil && (hasSaveableChanges || hasUnsubmittedComment)
    }
    @ObservationIgnored private var unlockPassword: String?
    var recoveryDiscarded = false
    var requiresRecoverySaveAs = false {
        didSet {
            guard requiresRecoverySaveAs, !oldValue, commentWriter != nil else { return }
            commentGeneration += 1
            commentWriter = CommentAutosave(root: recoveryStore.root,
                file: recentFile.url.appendingPathExtension("recovered-" + id.uuidString))
            enqueueComments()
        }
    }
    private(set) var recovery: RecoveryRecord?
    var recoveryIdentity: UUID { recovery?.id ?? recoverySessionID }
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
    var canEditComments: Bool { !historyLoading && mutationRestrictions.isEmpty && document.allowsCommenting && !document.isEncrypted }
    var hasChanges: Bool {
        (recovery.map { $0.history.currentDigest != $0.history.savedDigest } ?? (undoStack.last?.id != savedEditID)) || workspace.drawing.textEdit.map {
            $0.isNew || workspace.drawing.textDraft != $0.drawing.text
        } == true
    }
    var canMoveHistory: Bool { !transitioning && pendingHistoryEdit == nil && !hasUnsubmittedComment && workspace.drawing.textEdit == nil }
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
        journal = historyJournal ?? HistoryJournal(root: recoveryStore.root)
        BackgroundActivityRegistry.shared.name(document: id, filename: filename)
        let token = BackgroundActivityRegistry.shared.begin("Converting history", document: id, blocksEditing: true)
        historyLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.historyLoading = false; BackgroundActivityRegistry.shared.end(token) }
            let writer = self.commentWriter!
            let generation = self.commentGeneration
            let fingerprint = await Task.detached { ImageDocumentIO.digest(data) }.value
            self.sourceFingerprint = fingerprint
            let root = self.recoveryStore.root
            let binding = await Task.detached { writer.binding(root: root, file: packageURL ?? url, fingerprint: fingerprint, data: data) }.value
            if self.commentGeneration == generation {
                self.commentWriter = binding.0
                self.commentSaveError = binding.2
                if let state = binding.1 {
                    self.commentState = state
                    self.commentWriter.restoreArchives(state.pendingArchives)
                    if state.needsEmbedding == true { self.commentContentRevision = 1 }
                    CommentIO.apply(state, to: self.document)
                    self.restoreCommentDraft()
                    self.annotationRevision += 1
                }
            }
            self.commentState.file = self.recentFile
            do {
                if let record = try await self.journal.load(packageURL ?? url) {
                    if await self.historyMatchesSource(record, data: data) {
                        guard self.recovery == nil else { return }
                        self.recovery = record
                        self.nextJournalRevision = record.journalRevision ?? 0
                        self.durableJournalRevision = self.nextJournalRevision
                        self.historySource = PDFDocument(data: record.history.sourceBaseline ?? record.history.baseline)
                        if let source = self.historySource { HistoryCodec.tag(source) }
                        if record.version < 3 { try await self.journal.save(record) }
                    }
                }
            } catch {
                self.historyLoadFailed = true
                self.journalFailure = error.localizedDescription
                self.recoveryError = "History could not be loaded: " + error.localizedDescription
            }
        }
    }

    func unlock(with password: String) -> Bool {
        guard document.unlock(withPassword: password) else { return false }
        unlockPassword = password
        searchIndex = PDFSearchIndex(data: savedData, password: password)
        return true
    }

    func refreshIfChanged() async {
        guard !sourceSaveInFlight, !editingBlocked else { return }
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
              deferredDiskVersion != version || (!hasSaveableChanges && !hasUnsubmittedComment) else { return }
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
        let restriction = restrictMutations()
        defer { mutationRestrictions.remove(restriction) }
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

        guard !hasSaveableChanges, !hasUnsubmittedComment else { throw RefreshError.unsavedChanges }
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
            previous.journalRevision = (previous.journalRevision ?? 0) + 1
            try await journal.save(previous)
        }
        checkpointGeneration = UUID()
        historyGeneration = UUID()
        recoverySessionID = UUID()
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
        enqueueComments()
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
        guard capabilities.sourceText, canEditComments, !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let commentID = UUID().uuidString
        let added = selectedLines(in: selection).compactMap { page, lines in
            PDFMarkup.makeComment(contents, lines: lines, id: commentID).map { PageAnnotation(page: page, annotation: $0) }
        }
        guard !added.isEmpty else { return nil }
        applyCommentAction(.annotations(added: added, removed: []))
        return added.first?.annotation
    }

    func updateComment(_ annotation: PDFAnnotation, text: String) -> Bool {
        guard canEditComments, annotation.page?.document === document,
              let before = PDFMarkup.commentText(in: annotation) ?? annotation.contents,
              before != text else { return false }
        let name = annotation.value(forAnnotationKey: .name) as? String
        let targets = commentGroup(for: name, fallback: annotation)
        if text.isEmpty && !before.isEmpty {
            for annotation in targets { collectComment(annotation, trackNative: true) }
            guard commentWriter.archive(commentState) else { return false }
        }
        for target in targets { PDFMarkup.setCommentText(text, on: target) }
        workspace.commentIndex = workspace.commentIndex.map { marker in
            guard targets.contains(where: { $0 === marker.annotation }) else { return marker }
            return CommentMarker(id: marker.id, number: marker.number, pageNumber: marker.pageNumber,
                page: marker.page, annotation: marker.annotation, bounds: marker.bounds, textBounds: marker.textBounds, text: text)
        }
        for annotation in targets { collectComment(annotation, trackNative: true) }
        autosaveComments()
        return true
    }

    @discardableResult
    func deleteComment(_ annotation: PDFAnnotation) -> Bool {
        guard canEditComments, annotation.page?.document === document else { return false }
        let name = annotation.value(forAnnotationKey: .name) as? String
        let targets = commentGroup(for: name, fallback: annotation)
        for target in targets { collectComment(target, trackNative: true) }
        guard commentWriter.archive(commentState) else { return false }
        let ids = Set(targets.compactMap { $0.value(forAnnotationKey: CommentIO.identity) as? String })
        commentState.removed = (commentState.removed ?? []) + commentState.comments.filter { ids.contains($0.id) }.map {
            RemovedComment(page: $0.page, id: $0.id, nativeID: $0.nativeID)
        }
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
        guard canEditComments, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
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
            annotation.setValue("gyrus-comment/" + UUID().uuidString, forAnnotationKey: .name)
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
        guard canMoveHistory, var record = recovery, position >= 0, position <= record.history.entries.count else { return }
        guard position != record.history.cursor else { return }
        let range = record.history.entries[min(position, record.history.cursor)..<max(position, record.history.cursor)]
        if range.count >= 64 && range.contains(where: { $0.operation?.changes.isEmpty == false }) {
            restoreHistoryInBackground(record, to: position)
            return
        }
        let span = HistoryInstrumentation.begin("HistoryReplay")
        defer { HistoryInstrumentation.end("HistoryReplay", span) }
        let token = BackgroundActivityRegistry.shared.begin("Restoring history", document: id, priority: 2)
        defer { BackgroundActivityRegistry.shared.end(token) }
        do {
            let transition = try HistoryEngine.transition(in: record.history, to: position)
            guard let historySource else { throw HistoryFailure.invalid }
            let mutation = try PreparedHistoryMutation(transition.operations, document: document, source: historySource, reverse: transition.reverse)
            _ = setVectorDisplayedAnnotations([])
            mutation.apply()
            record.history.cursor = position
            let changedPages = Set(transition.operations.flatMap { $0.changes.map(\.page) })
            if !changedPages.isEmpty, !commentState.comments.isEmpty || commentState.removed?.isEmpty == false {
                CommentIO.apply(commentState, to: document, pages: changedPages)
                commentGroups = [:]
            }
            workspace.drawing = PDFDrawingSession()
            workspace.comment = nil
            workspace.textSelection = nil
            layoutRevision += 1
            annotationRevision += 1
            recovery = record
            persistRecovery()
        } catch { recoveryError = error.localizedDescription }
    }

    private func restoreHistoryInBackground(_ captured: RecoveryRecord, to position: Int) {
        let restriction = restrictMutations()
        let token = BackgroundActivityRegistry.shared.begin("Restoring history", document: id, blocksEditing: true, priority: 2)
        let generation = historyGeneration
        let identity = ObjectIdentifier(document)
        let comments = commentState
        var target = captured.history
        target.cursor = position
        let history = target
        historyControlTask = Task { @MainActor in
            defer { mutationRestrictions.remove(restriction); BackgroundActivityRegistry.shared.end(token) }
            do {
                let data = try await PDFEngine.run(.interactive) {
                    let candidate = try HistoryCodec.render(history)
                    CommentIO.apply(comments, to: candidate)
                    return try HistoryCodec.encode(candidate)
                }
                guard generation == historyGeneration, identity == ObjectIdentifier(document), var current = recovery,
                      current.id == captured.id, current.history.currentDigest == captured.history.currentDigest else { return }
                guard let restored = PDFDocument(data: data), restored.pageCount == document.pageCount else { throw HistoryFailure.invalid }
                _ = setVectorDisplayedAnnotations([])
                document = restored
                current.history.cursor = position
                recovery = current
                commentGroups = [:]
                workspace.drawing = PDFDrawingSession()
                workspace.comment = nil
                workspace.textSelection = nil
                layoutRevision += 1
                annotationRevision += 1
                persistRecovery()
            } catch { recoveryError = error.localizedDescription }
        }
    }

    private func collectComments() {
        for index in 0..<document.pageCount {
            for annotation in document.page(at: index)?.annotations ?? [] {
                if annotation.type == "Text" || PDFMarkup.commentText(in: annotation) != nil { collectComment(annotation) }
            }
        }
    }

    private func commentGroup(for name: String?, fallback: PDFAnnotation) -> [PDFAnnotation] {
        guard let name, name.hasPrefix("gyrus-comment/"), fallback.type != "Text" else { return [fallback] }
        if let group = commentGroups[name], group.contains(where: { $0 === fallback }) { return group }
        let group = (0..<document.pageCount).flatMap { index in
            (document.page(at: index)?.annotations ?? []).filter { $0.value(forAnnotationKey: .name) as? String == name }
        }
        commentGroups[name] = group
        return group.isEmpty ? [fallback] : group
    }

    private func collectComment(_ annotation: PDFAnnotation, trackNative: Bool = false) {
        guard let page = annotation.page else { return }
        let drawingHost = PDFDrawing.id(of: annotation).map { "gyrus-drawing-v1/" + $0.uuidString }
        let name = annotation.value(forAnnotationKey: .name) as? String
        let isNative = drawingHost == nil && name?.hasPrefix("gyrus-comment/") != true && PDFMarkup.commentText(in: annotation) == nil
        if isNative && !trackNative { return }
        let nativeID = isNative ? HistoryCodec.identity(annotation) : nil
        let existingHostID = drawingHost.flatMap { host in commentState.comments.first { $0.host == host }?.id }
        let id = annotation.value(forAnnotationKey: CommentIO.identity) as? String ?? existingHostID ?? UUID().uuidString
        annotation.setValue(id, forAnnotationKey: CommentIO.identity)
        if let name, name.hasPrefix("gyrus-comment/") {
            if !(commentGroups[name] ?? []).contains(where: { $0 === annotation }) { commentGroups[name, default: []].append(annotation) }
        }
        let text = PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? ""
        if let index = commentState.comments.firstIndex(where: { $0.id == id }) {
            commentState.comments[index].text = text
            return
        }
        let host: String?
        var payload: Data?
        var pointBounds: CGRect?
        if let drawingID = PDFDrawing.id(of: annotation) {
            let target = "gyrus-drawing-v1/" + drawingID.uuidString
            host = target
            annotation.setValue(target, forAnnotationKey: CommentIO.host)
            pointBounds = CGRect(x: annotation.bounds.midX, y: annotation.bounds.midY, width: 18, height: 18)
        } else if !isNative && annotation.type == "Text" {
            host = nil
            pointBounds = annotation.bounds
        } else if !isNative {
            host = nil
            let carrier = PDFDocument()
            let sheet = PDFPage()
            sheet.setBounds(page.bounds(for: .mediaBox), for: .mediaBox)
            if let copy = annotation.copy() as? PDFAnnotation { sheet.addAnnotation(copy) }
            carrier.insert(sheet, at: 0)
            payload = carrier.dataRepresentation()
        } else { host = nil; payload = nil }
        commentState.comments.append(SavedComment(id: id, page: document.index(for: page), host: host, annotationPDF: payload, text: text, nativeID: nativeID, pointBounds: pointBounds))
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
        if case .note(let annotation) = workspace.comment?.content {
            if hasUnsubmittedComment, let page = annotation.page {
                commentState.draft = CommentDraft(text: workspace.commentDraft,
                    regions: [.init(page: document.index(for: page), bounds: annotation.bounds)], host: nil,
                    isTextSelection: false, noteID: HistoryCodec.identity(annotation))
                enqueueComments()
            }
            return
        }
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
        enqueueComments()
    }

    private func restoreCommentDraft() {
        guard let draft = commentState.draft, let first = draft.regions.first,
              let page = document.page(at: first.page) else { return }
        if let id = draft.noteID, let annotation = page.annotations.first(where: { HistoryCodec.identity($0) == id }) {
            workspace.comment = .note(annotation, page: page, bounds: first.bounds)
        } else if let host = draft.host, let id = UUID(uuidString: String(host.dropFirst("gyrus-drawing-v1/".count))) {
            workspace.comment = .draft(.drawing(page, id))
        } else if draft.isTextSelection {
            workspace.comment = .draft(.regions(draft.regions.compactMap { region in document.page(at: region.page).map { ($0, region.bounds) } }))
        } else { workspace.comment = .draft(.point(page, first.bounds)) }
        workspace.commentDraft = draft.text
    }

    func retryCommentAutosave() {
        saveCommentDraft()
        enqueueComments()
    }

    func autosaveComments() {
        commentState.draft = nil
        commentContentRevision += 1
        enqueueComments()
        requestStandaloneSnapshot()
    }

    private func enqueueComments() {
        guard !recoveryDiscarded else { return }
        commentState.file = recentFile
        commentState.sourceFingerprint = sourceFingerprint
        commentState.needsEmbedding = commentContentRevision != savedCommentRevision
        commentRevision += 1
        let revision = commentRevision
        let generation = commentGeneration
        if commentActivity == nil {
            commentActivity = BackgroundActivityRegistry.shared.begin("Saving comments", document: id)
        }
        commentWriter.enqueue(CommentAutosave.Request(revision: revision, state: commentState,
            baseline: savedData, image: imagePayload, completion: { [weak self] revision, error in
                guard let self, self.commentGeneration == generation, revision >= self.commentCompletedRevision else { return }
                if let error { self.commentSaveError = "Comments could not be saved: " + error }
                else {
                    self.commentCompletedRevision = revision
                    if revision == self.commentRevision { self.commentSaveError = nil }
                }
                if revision == self.commentRevision { self.endCommentActivity() }
            }))
    }

    private func endCommentActivity() {
        if let commentActivity { BackgroundActivityRegistry.shared.end(commentActivity); self.commentActivity = nil }
    }

    func flushCommentsAsync() async throws {
        let generation = commentGeneration
        let revision = commentRevision
        let result = try await commentWriter.flushAsync(through: revision)
        guard generation == commentGeneration else { return }
        commentCompletedRevision = max(commentCompletedRevision, result.revision)
        if let error = result.error {
            if revision == commentRevision { commentSaveError = "Comments could not be saved: " + error }
            throw HistoryFailure.storage(error)
        }
        if revision == commentRevision { commentSaveError = nil; endCommentActivity() }
    }

    func captureDraftRecovery() {
        guard !recoveryDiscarded else { return }
        saveCommentDraft()
        guard workspace.drawing.textEdit != nil || recovery != nil else { return }
        if recovery == nil {
            let baseline = savedData
            let state = UUID().uuidString
            recovery = RecoveryRecord(version: 2, id: recoverySessionID, file: recentFile, history: DocumentHistory(sourceBaseline: baseline, baseline: baseline,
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
        let restriction = restrictMutations()
        defer { mutationRestrictions.remove(restriction) }
        let token = BackgroundActivityRegistry.shared.begin("Converting history", document: id, blocksEditing: true, priority: 3)
        defer { BackgroundActivityRegistry.shared.end(token) }
        await waitForHistory()
        let record = try await Task.detached { () throws -> RecoveryRecord in
            var value = input
            value.history = try HistoryCodec.migrate(value.history)
            value.version = 2
            value.standaloneSnapshotURL = nil
            return value
        }.value
        recovery = record
        historyGeneration = UUID()
        nextJournalRevision = record.journalRevision ?? 0
        durableJournalRevision = 0
        historySource = PDFDocument(data: record.history.sourceBaseline ?? record.history.baseline)
        if let source = historySource { HistoryCodec.tag(source) }
        let url = record.commentStorageURL
        let storedComments = await Task.detached {
            url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(CommentState.self, from: $0) }
        }.value
        restoreDrafts(storedComments: storedComments)
        persistRecovery()
        try await flushHistory()
    }

    private func restoreDrafts(storedComments: CommentState?) {
        guard let record = recovery else { return }
        if let comments = storedComments ?? record.independentComments {
            commentState = comments
            CommentIO.apply(comments, to: document)
            commentGroups = [:]
            collectComments()
            restoreCommentDraft()
            recovery?.independentComments = nil
            enqueueComments()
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

    func persistRecovery(clean: Bool = false, operationBytes: Int = 0) {
        guard !recoveryDiscarded, var record = recovery else { return }
        record.version = 2
        record.readingState = readingState
        record.commentStorageURL = commentWriter.url
        record.updatedAt = Date()
        record.needsRecovery = !clean && (hasSaveableChanges || hasUnsubmittedComment)
        record.commentDraft = workspace.commentDraft
        do { try record.history.trim(historyLimit) } catch { recoveryError = error.localizedDescription; return }
        recovery = record
        enqueueHistory(record, operationBytes: operationBytes)
    }

    /// The latest snapshot covers the accepted transitions in this batch, including any
    /// confirmed branch replacement. At most one write and one pending snapshot are retained.
    @discardableResult
    private func enqueueHistory(_ snapshot: RecoveryRecord, operationBytes: Int = 0) -> Int {
        var record = snapshot
        nextJournalRevision += 1
        record.journalRevision = nextJournalRevision
        recovery?.journalRevision = nextJournalRevision
        pendingJournalSnapshot = record
        if operationBytes > 0 {
            pendingHistoryWrites += 1
            pendingHistoryBytes += operationBytes
        }
        if storageBackpressured && backlogActivity == nil {
            backlogActivity = BackgroundActivityRegistry.shared.begin("Waiting for storage", document: id, blocksEditing: true, priority: 3)
        }
        startJournalDrain()
        return nextJournalRevision
    }

    private func startJournalDrain() {
        guard journalFailure == nil, journalTail == nil, pendingJournalSnapshot != nil else { return }
        let generation = historyGeneration
        let token = BackgroundActivityRegistry.shared.begin("Saving history", document: id)
        journalTail = Task { @MainActor [weak self] in
            defer { BackgroundActivityRegistry.shared.end(token) }
            guard let self else { return }
            defer { self.journalTail = nil }
            while generation == self.historyGeneration, let record = self.pendingJournalSnapshot {
                self.pendingJournalSnapshot = nil
                let writes = self.pendingHistoryWrites
                let bytes = self.pendingHistoryBytes
                do {
                    let acknowledgement = try await self.journal.save(record, generation: generation)
                    guard acknowledgement.session == record.id, acknowledgement.generation == self.historyGeneration,
                          acknowledgement.durableRevision >= (record.journalRevision ?? 0) else { throw HistoryFailure.invalid }
                    self.durableJournalRevision = acknowledgement.durableRevision
                    self.pendingHistoryWrites -= writes
                    self.pendingHistoryBytes -= bytes
                    self.historyAdmission.release(bytes)
                    self.journalFailure = nil
                    if self.recoveryError?.hasPrefix("Recovery unavailable:") == true { self.recoveryError = nil }
                    self.finishHistoryBarriers()
                    if !self.storageBackpressured, let activity = self.backlogActivity {
                        BackgroundActivityRegistry.shared.end(activity)
                        self.backlogActivity = nil
                    }
                } catch {
                    guard generation == self.historyGeneration else { return }
                    if self.pendingJournalSnapshot == nil { self.pendingJournalSnapshot = record }
                    self.journalFailure = error.localizedDescription
                    self.recoveryError = "Recovery unavailable: " + error.localizedDescription
                    self.finishHistoryBarriers(error)
                    return
                }
            }
        }
    }

    private func historyMatchesSource(_ record: RecoveryRecord, data: Data) async -> Bool {
        let writer = commentWriter!
        return await Task.detached {
            (record.sourceDigest ?? record.history.savedDigest) == ImageDocumentIO.digest(data) || writer.recognizes(data)
        }.value
    }

    func retryHistoryPersistence() {
        if !historyLoadFailed || recovery != nil {
            historyLoadFailed = false
            journalFailure = nil
            persistRecovery()
            return
        }
        historyLoadFailed = false; historyLoading = true
        let token = BackgroundActivityRegistry.shared.begin("Converting history", document: id, blocksEditing: true)
        historyLoadTask = Task { @MainActor in
            defer { historyLoading = false; BackgroundActivityRegistry.shared.end(token) }
            do {
                if let record = try await journal.load(imagePackageURL ?? recentFile.url),
                   await historyMatchesSource(record, data: savedData) {
                    if record.version < 3 { try await journal.save(record) }
                    recovery = record
                    nextJournalRevision = record.journalRevision ?? 0
                    durableJournalRevision = nextJournalRevision
                    historySource = PDFDocument(data: record.history.sourceBaseline ?? record.history.baseline)
                    if let source = historySource { HistoryCodec.tag(source) }
                }
                journalFailure = nil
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
        let revision = nextJournalRevision
        try Task.checkCancellation()
        if durableJournalRevision >= revision { return }
        if let journalFailure, journalTail == nil { throw HistoryFailure.storage(journalFailure) }
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { historyBarriers[token] = (revision, continuation) }
            }
        } onCancel: {
            Task { @MainActor in self.historyBarriers.removeValue(forKey: token)?.1.resume(throwing: CancellationError()) }
        }
    }

    private func finishHistoryBarriers(_ error: Error? = nil) {
        let ready = historyBarriers.filter { error != nil || $0.value.0 <= durableJournalRevision }
        for (token, (_, continuation)) in ready {
            historyBarriers.removeValue(forKey: token)
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume() }
        }
    }

    private func requestCheckpoint() {
        guard editsSinceCheckpoint >= 64 || bytesSinceCheckpoint >= 8 * 1024 * 1024 else { return }
        if checkpointRunning { checkpointNeeded = true; return }
        checkpointTask?.cancel()
        let now = ContinuousClock.now
        let first = checkpointRequestedAt ?? now
        checkpointRequestedAt = first
        let deadline = min(now.advanced(by: .seconds(1)), first.advanced(by: .seconds(4)))
        let generation = historyGeneration
        let checkpointEpoch = checkpointGeneration
        checkpointTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, generation == self.historyGeneration, checkpointEpoch == self.checkpointGeneration, let captured = self.recovery else { return }
            self.checkpointRunning = true
            self.checkpointNeeded = false
            self.checkpointRequestedAt = nil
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
                let revision = self.enqueueHistory(current)
                try await self.flushJournal()
                guard self.durableJournalRevision >= revision else { return }
                self.editsSinceCheckpoint = max(0, self.editsSinceCheckpoint - capturedEdits)
                self.bytesSinceCheckpoint = max(0, self.bytesSinceCheckpoint - capturedBytes)
            } catch PDFEngine.Deferred.memoryPressure {}
            catch { self.recoveryError = "Recovery checkpoint failed: \(error.localizedDescription)" }
        }
    }

    private func requestStandaloneSnapshot() {
        guard !snapshotSuspended, !recoveryDiscarded else { return }
        snapshotPending = true
        guard snapshotTask == nil else { return }
        snapshotTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.snapshotTask = nil }
            while self.snapshotPending {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self.snapshotPending = false
                guard !self.snapshotSuspended, self.hasSaveableChanges else { continue }
                let state = UUID().uuidString
                let history = DocumentHistory(baseline: self.savedData, savedDigest: state, baselineDigest: state)
                let snapshot = self.recovery ?? RecoveryRecord(id: self.recoverySessionID, file: self.recentFile, history: history, readingState: self.readingState)
                let comments = self.commentState
                let generation = self.historyGeneration
                let revision = self.commentContentRevision
                let root = self.recoveryStore.root
                do {
                    try await PDFEngine.run(.maintenance) {
                        try RecoverySnapshot.publish(snapshot, comments: comments, commentRevision: revision, generation: generation, root: root)
                    }
                } catch is CancellationError { return }
                catch PDFEngine.Deferred.memoryPressure {}
                catch { if self.recoveryError == nil { self.recoveryError = "Recovery copy could not be written: " + error.localizedDescription } }
            }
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
        if needsImageSaveLocation || requiresRecoverySaveAs {
            throw ImageDocumentIO.failure("Choose Save As to save this document.")
        }
        if let pendingOrdinarySave { return try await pendingOrdinarySave.value }
        if let ordinarySave {
            let pending = Task { @MainActor in
                _ = await ordinarySave.result
                pendingOrdinarySave = nil
                try await saveAsync()
            }
            pendingOrdinarySave = pending
            return try await pending.value
        }
        let url = try imagePackageURL ?? recentFile.resolveURL()
        let task = Task { @MainActor in
            defer { ordinarySave = nil }
            try await writeAsync(to: url)
        }
        ordinarySave = task
        try await task.value
    }

    func writeAsync(to url: URL, emergency: Bool = false) async throws {
        guard !sourceSaveInFlight else { throw HistoryFailure.storage("A document save is already in progress.") }
        if capabilities.isImage && !ImageDocumentIO.isPackage(url) {
            throw ImageDocumentIO.failure("Save editable image annotations as a .gyrusimage document.")
        }
        let sameDestination = ImageDocumentIO.sameFile(url, imagePackageURL ?? recentFile.url)
        if sameDestination && (requiresRecoverySaveAs || emergency) {
            throw ImageDocumentIO.failure("Choose a new destination for this recovery copy.")
        }
        if !editingBlocked { finishDrawingText() }
        guard !showsHistoryBranchWarning else { throw HistoryFailure.storage("Confirm or cancel the pending history edit before saving.") }
        saveCommentDraft()

        sourceSaveInFlight = true
        defer { sourceSaveInFlight = false }
        let token = BackgroundActivityRegistry.shared.begin("Saving document", document: id, priority: 3)
        defer { BackgroundActivityRegistry.shared.end(token) }

        if recovery == nil {
            let state = UUID().uuidString
            recovery = RecoveryRecord(version: 2, id: recoverySessionID, file: recentFile,
                history: DocumentHistory(sourceBaseline: savedData, baseline: savedData, savedDigest: state, baselineDigest: state),
                readingState: readingState, sourceDigest: sourceFingerprint, imageSource: imagePayload?.source, imageMetadata: imagePayload?.metadata)
        }
        guard let captured = recovery else { throw HistoryFailure.invalid }
        let state = DocumentStateID(rawValue: captured.history.currentDigest ?? captured.history.savedDigest)
        let livePDF: Data?
        if emergency {
            livePDF = withNativeDrawingVisibility { document.dataRepresentation() }
            guard livePDF != nil else { throw HistoryFailure.invalid }
        } else { livePDF = nil }
        let access = url.startAccessingSecurityScopedResource()
        let selectedVersion = DestinationVersion(url, package: capabilities.isImage)
        if access { url.stopAccessingSecurityScopedResource() }
        let capturedCommentRevision = commentContentRevision
        let request = SaveRequest(session: captured.id, generation: historyGeneration, history: captured.history, state: state, revision: captured.journalRevision ?? 0,
                                  comments: commentState, commentRevision: capturedCommentRevision, destination: url, expectedData: sameDestination ? savedData : nil,
                                  selectedVersion: selectedVersion, image: imagePayload, emergencyPDF: livePDF)
        let receipt = try await journal.saveService.write(request)
        if emergency {
            saveWarning = receipt.warning ?? "Saved a copy of the open PDF. Its recovery history is unchanged."
            return
        }

        savedData = receipt.data
        savedVersion = receipt.destinationVersion.container
        savedCommentRevision = capturedCommentRevision
        sourceFingerprint = receipt.fingerprint
        observedDiskVersion = nil
        deferredDiskVersion = nil
        if capabilities.isImage {
            imagePackageURL = url
            packageVersion = receipt.destinationVersion.members?.first ?? nil
            if let sourceImageURL { ImageCompanions.record(source: sourceImageURL, package: url) }
        }
        recovery?.history.savedDigest = receipt.state.rawValue
        recovery?.sourceDigest = receipt.fingerprint
        recovery?.fileCommitRevision = request.revision
        recovery?.file = RecentDocument(url: url)
        recentFile = RecentDocument(url: url)
        BackgroundActivityRegistry.shared.name(document: id, filename: filename)
        requiresRecoverySaveAs = false
        if !sameDestination {
            commentGeneration += 1
            commentWriter = CommentAutosave(root: recoveryStore.root, file: url)
        }
        if commentRevision > 0 || !commentState.comments.isEmpty { enqueueComments() }
        readingState.store(for: url)
        persistRecovery()
        saveWarning = receipt.warning ?? (journalFailure == nil ? nil : "The document was saved. Local recovery needs attention.")
    }

    func discardRecoveryAsync() async throws {
        let restriction = restrictMutations()
        defer { mutationRestrictions.remove(restriction) }
        snapshotSuspended = true
        defer { snapshotSuspended = false }
        snapshotTask?.cancel()
        await snapshotTask?.value
        let token = BackgroundActivityRegistry.shared.begin("Updating recovery", document: id, blocksEditing: true)
        defer { BackgroundActivityRegistry.shared.end(token) }
        checkpointGeneration = UUID(); checkpointTask?.cancel()
        saveCommentDraft()
        captureDraftRecovery()
        try await flushCommentsAsync()
        try await flushHistory()
        guard let record = recovery else { cancelCommentDraft(); try await flushCommentsAsync(); return }
        if commentState.draft != nil {
            guard commentWriter.archive(commentState) else { throw HistoryFailure.storage("The comment archive is full.") }
            try await flushCommentsAsync()
        }
        recoveryDiscarded = true
        var completed = false
        defer { if !completed { recoveryDiscarded = false } }
        await journal.close(record.id)
        let store = recoveryStore
        try await Task.detached { try store.moveToTrash(record.id) }.value
        historyGeneration = UUID()
        workspace.comment = nil; workspace.commentDraft = ""
        recoveryDiscarded = false
        if commentState.draft != nil {
            commentState.draft = nil
            enqueueComments()
        }
        recovery = nil; recoveryDiscarded = true; completed = true
    }

    func prepareToClose() async throws {
        try Task.checkCancellation()
        let restriction = restrictMutations()
        defer { mutationRestrictions.remove(restriction) }
        checkpointGeneration = UUID()
        checkpointTask?.cancel()
        let token = BackgroundActivityRegistry.shared.begin("Finishing saves", document: id, priority: 4)
        defer { BackgroundActivityRegistry.shared.end(token) }
        saveCommentDraft()
        do { try await waitForCloseWrite { try await self.flushCommentsAsync() } }
        catch is CancellationError { throw CancellationError() }
        catch { if hasSaveableChanges || hasUnsubmittedComment { throw error } }
        if (historyLoading || historyLoadFailed || journalFailure != nil) && !hasSaveableChanges && !hasUnsubmittedComment { return }
        persistRecovery(clean: !hasSaveableChanges && !hasUnsubmittedComment)
        do {
            try await waitForCloseWrite { try await self.flushJournal() }
            if let id = recovery?.id { await journal.close(id) }
        }
        catch is CancellationError { throw CancellationError() }
        catch { if hasChanges { throw error } }
        try Task.checkCancellation()
    }

    private func waitForCloseWrite(_ flush: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await flush() }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                throw HistoryFailure.storage("Recovery storage is taking too long. Save a copy or wait and try closing again.")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    func exportImageAsync(to url: URL, asPDF: Bool) async throws {
        guard imagePayload != nil else { return }
        if !editingBlocked { finishDrawingText() }
        guard !showsHistoryBranchWarning else { throw HistoryFailure.invalid }
        let token = BackgroundActivityRegistry.shared.begin("Exporting document", document: id, priority: 2)
        defer { BackgroundActivityRegistry.shared.end(token) }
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
        let restriction = restrictMutations()
        let token = BackgroundActivityRegistry.shared.begin("Updating history", document: id, blocksEditing: true, priority: 3)
        checkpointGeneration = UUID()
        checkpointTask?.cancel()
        historyControlTask = Task { @MainActor in
            defer { mutationRestrictions.remove(restriction); BackgroundActivityRegistry.shared.end(token) }
            do {
                let baseline = try await journal.materialize(captured.history)
                guard var record = recovery, record.id == captured.id else { return }
                record.history = DocumentHistory(lastSequence: captured.history.lastSequence,
                    sourceBaseline: captured.history.sourceBaseline ?? captured.history.baseline,
                    baseline: baseline, savedDigest: record.history.savedDigest, baselineDigest: captured.history.currentDigest)
                record.needsRecovery = hasSaveableChanges || hasUnsubmittedComment
                record.history.baselineID = UUID()
                recovery = record
                enqueueHistory(record)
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
        guard !editingBlocked, let action = pendingHistoryEdit, let record = recovery,
              pendingHistoryDocument == ObjectIdentifier(document), pendingHistoryCursor == record.history.cursor,
              pendingHistoryTip == record.history.entries.last?.id else { cancelHistoryBranchEdit(); return }
        cancelHistoryBranchEdit()
        if perform(action, replacingFuture: true), workspace.drawing.textEdit != nil { finishDrawingText() }
    }

    @discardableResult
    private func perform(_ action: Edit.Action, replacingFuture: Bool = false) -> Bool {
        guard !editingBlocked else { return false }
        if !replacingFuture, let history = recovery?.history, history.cursor < history.entries.count {
            if pendingHistoryEdit == nil {
                pendingHistoryEdit = action
                pendingHistoryDocument = ObjectIdentifier(document)
                pendingHistoryCursor = history.cursor
                pendingHistoryTip = history.entries.last?.id
                showsHistoryBranchWarning = true
            }
            return false
        }
        if recovery == nil {
            let state = UUID().uuidString
            recovery = RecoveryRecord(version: 2, id: recoverySessionID, file: recentFile,
                history: DocumentHistory(sourceBaseline: savedData, baseline: savedData, savedDigest: state, baselineDigest: state),
                readingState: readingState, sourceDigest: sourceFingerprint, imageSource: imagePayload?.source, imageMetadata: imagePayload?.metadata)
        }
        var operation = portableOperation(action)
        let cost = operation.estimatedBytes
        guard cost <= 64 * 1024 * 1024 - pendingHistoryBytes, historyAdmission.reserve(cost) else {
            recoveryError = "This edit exceeds the available recovery buffer. Wait for storage or save a copy."
            return false
        }
        if replacingFuture {
            checkpointGeneration = UUID()
            checkpointTask?.cancel()
        }
        apply(action)
        operation.changes = operation.changes.map { change in
            let index = document.page(at: change.page)?.annotations.filter { !HistoryCodec.isComment($0) }.firstIndex { HistoryCodec.identity($0) == change.id }
            return HistoryOperation.Change(page: change.page, id: change.id, before: change.before, after: change.after,
                beforeIndex: change.beforeIndex, afterIndex: change.after == nil ? nil : index)
        }
        let entry = historyEntry(action, operation: operation, history: recovery!.history)
        HistoryEngine.accept(entry, in: &recovery!.history, replacingFuture: replacingFuture)
        editsSinceCheckpoint += 1; bytesSinceCheckpoint += operation.estimatedBytes
        persistRecovery(operationBytes: cost)
        requestCheckpoint()
        requestStandaloneSnapshot()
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
