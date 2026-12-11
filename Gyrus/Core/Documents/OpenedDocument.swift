import PDFKit
import SwiftUI

@Observable
final class OpenedDocument: Identifiable {
    let id = UUID()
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
    private var savedEditID: UUID?
    private var undoStack: [Edit] = []
    private var redoStack: [Edit] = []
    // These annotations are rendered by the reader overlay while their native display is suppressed.
    @ObservationIgnored private var vectorDisplayedAnnotations: Set<PDFAnnotation> = []

    var filename: String { imagePayload?.metadata.filename ?? recentFile.filename }
    var canEdit: Bool { document.allowsDocumentChanges && !document.isEncrypted }
    var canAnnotate: Bool { document.allowsCommenting && !document.isEncrypted }
    var hasChanges: Bool {
        undoStack.last?.id != savedEditID || workspace.drawing.textEdit.map {
            $0.isNew || workspace.drawing.textDraft != $0.drawing.text
        } == true
    }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    init(recentFile: RecentDocument, document: PDFDocument, data: Data, url: URL,
         readingState: PDFReadingState = PDFReadingState(),
         image: ImageDocumentIO.Payload? = nil, packageURL: URL? = nil) {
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
    }

    func unlock(with password: String) -> Bool {
        guard document.unlock(withPassword: password) else { return false }
        unlockPassword = password
        searchIndex = PDFSearchIndex(data: savedData, password: password)
        return true
    }

    func refreshIfChanged() async {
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
        try await refreshFromDisk(expectedVersion: nil)
    }

    private func refreshFromDisk(expectedVersion: FileVersion?) async throws {
        guard imagePayload == nil else { return }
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
        perform(.annotations(added: added, removed: []))
        return added.first?.annotation
    }

    func updateComment(_ annotation: PDFAnnotation, text: String) -> Bool {
        guard canAnnotate, annotation.page?.document === document,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let before = PDFMarkup.commentText(in: annotation) ?? annotation.contents,
              before != text else { return false }
        let name = annotation.value(forAnnotationKey: .name) as? String
        let targets: [PDFAnnotation]
        if let name, name.hasPrefix("gyrus-comment/") {
            targets = (0..<document.pageCount).flatMap { index in
                (document.page(at: index)?.annotations ?? []).filter {
                    $0.value(forAnnotationKey: .name) as? String == name && PDFMarkup.commentText(in: $0) != nil
                }
            }
        } else {
            targets = [annotation]
        }
        let previous = targets.map { PDFMarkup.commentText(in: $0) ?? $0.contents ?? "" }
        perform(.commentText(targets, before: previous, after: text))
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
        perform(.drawingAnnotations(page, changes: changes))
        return true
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
        case .text(let selection):
            return addComment(text, to: selection)
        case .point(let page, let bounds):
            guard page.document === document else { return nil }
            let annotation = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
            annotation.color = .systemYellow
            annotation.contents = text
            perform(.annotations(added: [PageAnnotation(page: page, annotation: annotation)], removed: []))
            return annotation
        case .drawing(let page, let id):
            guard page.document === document,
                  let index = page.annotations.firstIndex(where: { PDFDrawing.id(of: $0) == id }) else { return nil }
            let original = page.annotations[index]
            guard PDFMarkup.commentText(in: original) == nil,
                  let annotation = PDFDrawing.read(original)?.makeAnnotation(comment: text) else { return nil }
            perform(.drawingAnnotations(page, changes: [DrawingChange(index: index, before: original, after: annotation)]))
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

    func undo() {
        guard let edit = undoStack.popLast() else { return }
        redoStack.append(edit)
        apply(edit.action, undoing: true)
    }

    func redo() {
        guard let edit = redoStack.popLast() else { return }
        undoStack.append(edit)
        apply(edit.action)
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
        guard editDrawings(on: edit.page, putting: [drawing]) || drawing == edit.drawing else { return }
        session.finishPlacement(of: drawing.kind)
        if session.tool == .select { session.select([drawing], on: edit.page) }
        session.textEdit = nil
        session.textDraft = ""
        session.textFrame = nil
        session.focusCanvas = UUID()
    }

    func save() throws {
        finishDrawingText()
        guard hasChanges else { return }
        if imagePayload != nil {
            guard let imagePackageURL else { throw ImageDocumentIO.failure("Choose Save As to save an editable Gyrus image document.") }
            try write(to: imagePackageURL, checkOriginal: true)
        } else {
            try write(to: recentFile.resolveURL(), checkOriginal: true)
        }
    }

    func write(to url: URL, checkOriginal: Bool = false) throws {
        finishDrawingText()
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

        if imagePayload != nil {
            try writeImage(to: url, checkOriginal: checkOriginal)
            return
        }
        if checkOriginal || url.standardizedFileURL == recentFile.url {
            guard let savedVersion, savedVersion == FileVersion(url: url) else {
                throw SaveError.fileChanged
            }
        }

        let data: Data
        if hasChanges {
            guard let updated = dataWithStandardHighlightColors() else { throw SaveError.serializationFailed }
            data = updated
        } else {
            data = savedData
        }

        try data.write(to: url, options: .atomic)
        savedVersion = FileVersion(url: url)
        observedDiskVersion = nil
        deferredDiskVersion = nil
        savedEditID = undoStack.last?.id
        savedData = data
        if url.standardizedFileURL != recentFile.url {
            recentFile = RecentDocument(url: url)
            readingState.store(for: recentFile.url)
        }
    }

    private func writeImage(to url: URL, checkOriginal: Bool) throws {
        guard let imagePayload, ImageDocumentIO.isPackage(url) else {
            throw ImageDocumentIO.failure("Save editable image annotations as a .gyrusimage document.")
        }
        if (checkOriginal || ImageDocumentIO.sameFile(url, imagePackageURL)),
           packageVersion != FileVersion(url: url.appendingPathComponent("annotations.pdf")) {
            throw SaveError.fileChanged
        }
        guard let pdf = dataWithStandardHighlightColors() else { throw SaveError.serializationFailed }
        try ImageDocumentIO.writePackage(.init(source: imagePayload.source, pdf: pdf, metadata: imagePayload.metadata), to: url)
        imagePackageURL = url
        packageVersion = FileVersion(url: url.appendingPathComponent("annotations.pdf"))
        savedEditID = undoStack.last?.id
        savedData = pdf
        if let sourceImageURL { ImageCompanions.record(source: sourceImageURL, package: url) }
        recentFile = RecentDocument(url: url)
        readingState.store(for: url)
    }

    func exportImage(to url: URL, asPDF: Bool) throws {
        finishDrawingText()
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

    private func perform(_ action: Edit.Action) {
        undoStack.append(Edit(action: action))
        redoStack.removeAll()
        apply(action)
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

    private func applyDrawingChanges(_ changes: [DrawingChange], on page: PDFPage, undoing: Bool) {
        guard let firstIndex = changes.map(\.index).min() else { return }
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
        for annotation in suffix { page.removeAnnotation(annotation) }
        for annotation in next { page.addAnnotation(annotation) }
    }

    private struct DrawingChange {
        let index: Int
        let before: PDFAnnotation?
        let after: PDFAnnotation?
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

    private enum SaveError: LocalizedError {
        case fileChanged
        case serializationFailed

        var errorDescription: String? {
            switch self {
            case .fileChanged: "The original file has changed or moved. Use Save As to save your edits to a different file."
            case .serializationFailed: "The edited PDF could not be created."
            }
        }
    }
}

