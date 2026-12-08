import PDFKit
import SwiftUI

@Observable
final class OpenedPDF: Identifiable {
    let id = UUID()
    let document: PDFDocument
    private(set) var searchIndex: PDFSearchIndex
    private(set) var recentFile: RecentPDF
    var readingState: PDFReadingState {
        didSet {
            if readingState != oldValue { readingState.store(for: recentFile.url) }
        }
    }
    private(set) var layoutRevision = 0
    private(set) var annotationRevision = 0
    private var savedData: Data
    private var savedVersion: FileVersion?
    private var savedEditID: UUID?
    private var undoStack: [Edit] = []
    private var redoStack: [Edit] = []
    // These annotations are rendered by the reader overlay while their native display is suppressed.
    @ObservationIgnored private var vectorDisplayedAnnotations: Set<PDFAnnotation> = []

    var filename: String { recentFile.filename }
    var canEdit: Bool { document.allowsDocumentChanges && !document.isEncrypted }
    var canAnnotate: Bool { document.allowsCommenting && !document.isEncrypted }
    var hasChanges: Bool { undoStack.last?.id != savedEditID }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    init(recentFile: RecentPDF, document: PDFDocument, data: Data, url: URL,
         readingState: PDFReadingState = PDFReadingState()) {
        self.recentFile = recentFile
        self.document = document
        self.readingState = readingState
        searchIndex = PDFSearchIndex(data: data)
        savedData = data
        savedVersion = FileVersion(url: url)
    }

    func unlock(with password: String) -> Bool {
        guard document.unlock(withPassword: password) else { return false }
        searchIndex = PDFSearchIndex(data: savedData, password: password)
        return true
    }

    func rotate(page index: Int, by degrees: Int) {
        guard canEdit, let page = document.page(at: index) else { return }
        let next = (page.rotation + degrees + 360) % 360
        perform(.rotation(page: page, before: page.rotation, after: next))
    }

    func addMarkup(_ markup: PDFTextMarkup, style: PDFMarkupStyle, dark: Bool, to selection: PDFSelection) {
        guard canAnnotate else { return }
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
        canAnnotate && !erasableMarkup(in: selection).isEmpty
    }

    func eraseMarkup(in selection: PDFSelection) {
        guard canAnnotate else { return }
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
        guard canAnnotate, !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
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

    func save() throws {
        guard hasChanges else { return }
        try write(to: recentFile.resolveURL(), checkOriginal: true)
    }

    func write(to url: URL, checkOriginal: Bool = false) throws {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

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
        savedEditID = undoStack.last?.id
        savedData = data
        if url.standardizedFileURL != recentFile.url {
            recentFile = RecentPDF(url: url)
            readingState.store(for: recentFile.url)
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

    private struct FileVersion: Equatable {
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

struct PDFPageJump {
    enum Target {
        case page(Int)
        case destination(PDFDestination)
        case comment(PDFPage, CGRect)
        case searchMatch(PDFSearchMatch)
    }

    let id = UUID()
    let target: Target
}

struct PDFCanvas: NSViewRepresentable {
    let document: PDFDocument
    let drawingTab: OpenedPDF
    let drawingSession: PDFDrawingSession
    let drawingBlockedByComment: Bool
    let onDrawingComment: (PDFCommentDraftTarget) -> Void
    let zoomPercent: Int
    let displayMode: PDFDisplayMode
    let isActive: Bool
    let layoutRevision: Int
    let annotationRevision: Int
    let pageJump: PDFPageJump?
    let searchMatches: [PDFSearchMatch]
    let selectedMatchID: PDFSearchMatch.ID?
    let selectionDismissal: UUID?
    let commentsMode: Bool
    let toggleComments: () -> Void
    let onCommentIndex: ([CommentMarker]) -> Void
    let commentAnchor: PDFCommentAnchor?
    let commentCardFrame: CGRect?
    let emphasizedComment: CommentMarker?
    let onSelectionChange: (PDFSelection?) -> Void
    let onCommentOpen: (PDFComment) -> Void
    let onClickOutsidePDF: (UUID) -> Void
    let onCommentAnchorChange: (CGRect) -> Void
    @Binding var currentPage: Int
    let initialViewport: PDFReadingState.Viewport?
    let onViewportChange: (PDFReadingState.Viewport) -> Void

    func makeNSView(context: Context) -> DocumentView {
        let view = DocumentView()
        view.backgroundColor = .underPageBackgroundColor
        view.displaysAsBook = false
        view.autoScales = false
        view.minScaleFactor = 0.001
        view.maxScaleFactor = 100
        return view
    }

    func updateNSView(_ view: DocumentView, context: Context) {
        view.isActive = isActive
        view.zoomPercent = zoomPercent
        let dark = context.environment.colorScheme == .dark
        let appearanceChanged = view.usesDarkHighlightColors != dark
        view.usesDarkHighlightColors = dark
        let isOpeningDocument = view.document !== document
        if isOpeningDocument {
            view.document = document
        }
        let currentPage = $currentPage
        view.onPageChange = { currentPage.wrappedValue = $0 }
        view.onViewportChange = onViewportChange
        view.onSelectionChange = onSelectionChange
        view.commentsMode = commentsMode
        view.toggleComments = toggleComments
        view.onCommentIndex = onCommentIndex
        view.onCommentOpen = onCommentOpen
        view.onClickOutsidePDF = onClickOutsidePDF
        view.onCommentAnchorChange = onCommentAnchorChange
        view.commentAnchor = commentAnchor
        view.commentCardFrame = commentCardFrame
        view.emphasizeComment(emphasizedComment)
        if view.selectionDismissal != selectionDismissal {
            view.selectionDismissal = selectionDismissal
            view.clearSelection()
        }
        let modeChanged = view.displayMode != displayMode
        let layoutChanged = view.layoutRevision != layoutRevision
        let destination = modeChanged || layoutChanged ? view.currentDestination : nil
        if modeChanged {
            view.displayMode = displayMode
        }
        if layoutChanged {
            view.layoutRevision = layoutRevision
            view.layoutDocumentView()
        }
        view.useOverlayScrollbars()
        view.updateScale()
        if isOpeningDocument {
            view.initialPage = currentPage.wrappedValue
            view.initialViewport = initialViewport
            view.restoreInitialPage()
        }
        if let pageJump, view.handledJump != pageJump.id {
            view.initialPage = nil
            view.initialViewport = nil
            view.handledJump = pageJump.id
            switch pageJump.target {
            case .page(let number):
                if let page = document.page(at: number - 1) { view.go(to: page) }
            case .destination(let target):
                view.goKeepingZoom(to: target)
            case .comment(let page, let bounds):
                view.go(to: bounds.insetBy(dx: -8, dy: -8), on: page)
            case .searchMatch(let match):
                if let page = document.page(at: match.pageIndex) {
                    if let first = match.bounds.first {
                        let bounds = match.bounds.dropFirst().reduce(first) { $0.union($1) }
                        view.go(to: bounds.insetBy(dx: -8, dy: -8), on: page)
                    } else {
                        view.go(to: page)
                    }
                }
            }
        } else if !isOpeningDocument, let destination {
            view.goKeepingZoom(to: destination)
        }
        let annotationsChanged = view.annotationRevision != annotationRevision
        if annotationsChanged || appearanceChanged {
            view.annotationRevision = annotationRevision
            view.refreshHighlightColors(redrawAnnotations: annotationsChanged)
        }
        view.highlight(searchMatches, selectedMatchID: selectedMatchID)
        view.updateDrawingOverlay(tab: drawingTab, session: drawingSession, active: isActive,
                                  commentBlocked: drawingBlockedByComment, onComment: onDrawingComment,
                                  onOpenComment: onCommentOpen)
        view.refreshCommentIndex()
        view.updateCommentPosition()
    }

    static func dismantleNSView(_ view: DocumentView, coordinator: ()) {
        view.stopMonitoringInput()
        view.stopVectorDisplay()
    }

    final class DocumentView: PDFView {
        var isActive = false
        var zoomPercent = 100
        var layoutRevision = 0
        var annotationRevision = 0
        var usesDarkHighlightColors = false
        var handledJump: UUID?
        var initialPage: Int?
        var initialViewport: PDFReadingState.Viewport?
        var onViewportChange: ((PDFReadingState.Viewport) -> Void)?
        private var viewportUpdateScheduled = false
        var selectionDismissal: UUID?
        var onPageChange: ((Int) -> Void)?
        var onSelectionChange: ((PDFSelection?) -> Void)?
        var commentsMode = false
        var toggleComments: (() -> Void)?
        var onCommentIndex: (([CommentMarker]) -> Void)?
        private var emphasizedComment: CommentMarker?
        private var indexedDocument: PDFDocument?
        private var indexedRevision: Int?
        private var commentIndexUpdateScheduled = false
        var onCommentOpen: ((PDFComment) -> Void)?
        var onClickOutsidePDF: ((UUID) -> Void)?
        var commentCardFrame: CGRect?
        var onCommentAnchorChange: ((CGRect) -> Void)?
        var commentAnchor: PDFCommentAnchor? {
            didSet {
                if commentAnchor?.id != oldValue?.id { publishedCommentPosition = nil }
            }
        }
        private var selectionUpdateScheduled = false
        private var commentPositionUpdateScheduled = false
        private var publishedCommentPosition: CGRect?
        private lazy var searchHighlight = SearchHighlightView(pdfView: self)
        private lazy var drawingOverlay = PDFDrawingOverlay(pdfView: self)
        private weak var observedClipView: NSClipView?
        private var inputMonitor: Any?

        override init(frame: NSRect) {
            super.init(frame: frame)
            NotificationCenter.default.addObserver(
                self, selector: #selector(pageDidChange), name: .PDFViewPageChanged, object: self
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(selectionDidChange), name: .PDFViewSelectionChanged, object: self
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(visiblePagesDidChange), name: .PDFViewVisiblePagesChanged, object: self
            )
            let commentClick = NSClickGestureRecognizer(target: self, action: #selector(openHighlightedComment(_:)))
            commentClick.delaysPrimaryMouseButtonEvents = false
            addGestureRecognizer(commentClick)
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stopMonitoringInput()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self] event in
                guard let self, self.isActive, let window = self.window, event.window === window else { return event }
                if event.type == .keyDown {
                    return self.scrollWithArrowKey(event) ? nil : event
                }
                if let id = self.commentAnchor?.id, self.isOutsidePDF(at: event.locationInWindow) {
                    DispatchQueue.main.async { [weak self] in self?.onClickOutsidePDF?(id) }
                }
                return event
            }
        }

        private func isOutsidePDF(at windowPoint: CGPoint) -> Bool {
            let point = convert(windowPoint, from: nil)
            let overlayPoint = CGPoint(x: point.x - bounds.minX,
                                       y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y)
            if commentCardFrame?.contains(overlayPoint) == true { return false }
            return !bounds.contains(point) || page(for: point, nearest: false) == nil
        }

        func stopMonitoringInput() {
            if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
            inputMonitor = nil
        }

        private func scrollWithArrowKey(_ event: NSEvent) -> Bool {
            guard !(window?.firstResponder is NSText),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let documentView, let scrollView = documentView.enclosingScrollView else { return false }

            let direction: CGFloat
            switch event.specialKey {
            case .upArrow: direction = -1
            case .downArrow: direction = 1
            default: return false
            }

            let clipView = scrollView.contentView
            let step = max(scrollView.verticalLineScroll, 32)
            var bounds = clipView.bounds
            bounds.origin.y += direction * step * (clipView.isFlipped ? 1 : -1)
            clipView.scroll(to: clipView.constrainBoundsRect(bounds).origin)
            scrollView.reflectScrolledClipView(clipView)
            return true
        }

        override func layout() {
            super.layout()
            useOverlayScrollbars()
            updateScale()
            restoreInitialPage()
            searchHighlight.frame = bounds
            searchHighlight.needsDisplay = true
            if drawingOverlay.superview != nil { drawingOverlay.viewDidScrollOrLayout() }
            updateCommentPosition()
        }

        func updateDrawingOverlay(tab: OpenedPDF, session: PDFDrawingSession, active: Bool, commentBlocked: Bool,
                                  onComment: @escaping (PDFCommentDraftTarget) -> Void,
                                  onOpenComment: @escaping (PDFComment) -> Void) {
            if active {
                if drawingOverlay.superview == nil {
                    drawingOverlay.frame = bounds
                    addSubview(drawingOverlay, positioned: .above, relativeTo: nil)
                }
                observeScrollPosition(documentView?.enclosingScrollView?.contentView)
            }
            if drawingOverlay.superview != nil {
                drawingOverlay.update(tab: tab, session: session, active: active, commentBlocked: commentBlocked,
                                      onComment: onComment, onOpenComment: onOpenComment)
            }
        }

        func stopVectorDisplay() {
            drawingOverlay.stopVectorDisplay()
        }

        func restoreInitialPage() {
            guard bounds.width > 64, bounds.height > 0, let initialPage,
                  let page = document?.page(at: initialPage - 1) else { return }
            self.initialPage = nil
            let viewport = initialViewport
            initialViewport = nil
            if let viewport, viewport.page > 0,
               let anchorPage = document?.page(at: viewport.page - 1) {
                goKeepingZoom(to: PDFDestination(page: anchorPage, at: viewport.point))
            } else if currentPage !== page {
                go(to: page)
            }
        }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if event.modifierFlags.contains(.command), openTextComment(at: point) { return }
            if let page = page(for: point, nearest: false),
               let note = page.annotation(at: convert(point, to: page)), note.type == "Text",
               note.contents?.isEmpty == false, let onCommentOpen {
                clearSelection()
                onCommentOpen(.note(note, page: page, bounds: note.bounds))
            } else {
                super.mouseDown(with: event)
            }
        }

        @objc private func openHighlightedComment(_ click: NSClickGestureRecognizer) {
            openTextComment(at: click.location(in: self))
        }

        @discardableResult
        private func openTextComment(at location: CGPoint) -> Bool {
            guard let onCommentOpen, let page = page(for: location, nearest: false) else { return false }
            let point = convert(location, to: page)
            for annotation in page.annotations.reversed() where annotation.bounds.contains(point) {
                guard PDFMarkup.commentText(in: annotation) != nil else { continue }
                let regions = PDFMarkup.quadRegions(of: annotation)
                guard regions.contains(where: { $0.contains(point) }) else { continue }
                clearSelection()
                let bounds = regions.reduce(CGRect.null) { $0.union($1) }
                onCommentOpen(.note(annotation, page: page, bounds: bounds))
                return true
            }
            return false
        }

        func emphasizeComment(_ marker: CommentMarker?) {
            guard emphasizedComment != marker else { return }
            emphasizedComment = marker
            highlightedSelections = marker.map { marker in
                marker.textBounds.compactMap { bounds in
                    let selection = marker.page.selection(for: bounds)
                    selection?.color = NSColor.systemTeal.withAlphaComponent(0.28)
                    return selection
                }
            } ?? []
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = super.menu(for: event)?.copy() as? NSMenu ?? NSMenu()
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let item = NSMenuItem(title: commentsMode ? "Hide Comments" : "View Comments",
                                  action: #selector(toggleCommentMenu), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            return menu
        }

        @objc private func toggleCommentMenu() { toggleComments?() }

        func refreshCommentIndex() {
            guard commentsMode, !commentIndexUpdateScheduled else { return }
            commentIndexUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.commentIndexUpdateScheduled = false
                guard self.commentsMode, let document = self.document else { return }
                if self.indexedDocument !== document || self.indexedRevision != self.annotationRevision {
                    self.indexedDocument = document
                    self.indexedRevision = self.annotationRevision
                    self.onCommentIndex?(CommentMarker.index(document))
                }
            }
        }

        func updateCommentPosition() {
            guard commentAnchor != nil, !commentPositionUpdateScheduled else { return }
            commentPositionUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.commentPositionUpdateScheduled = false
                guard let anchor = self.commentAnchor else { return }
                let visible = self.visiblePages
                for region in anchor.regions where visible.contains(region.page) {
                    let rect = self.convert(region.bounds, from: region.page).intersection(self.bounds)
                    guard !rect.isEmpty else { continue }
                    let top = self.isFlipped ? rect.minY - self.bounds.minY : self.bounds.maxY - rect.maxY
                    let position = CGRect(x: rect.minX - self.bounds.minX, y: top,
                                          width: rect.width, height: rect.height)
                    if self.publishedCommentPosition != position {
                        self.publishedCommentPosition = position
                        self.onCommentAnchorChange?(position)
                    }
                    break
                }
            }
        }

        override func cancelOperation(_ sender: Any?) {
            if currentSelection != nil {
                clearSelection()
            } else {
                super.cancelOperation(sender)
            }
        }

        @objc private func selectionDidChange() {
            guard !selectionUpdateScheduled else { return }
            selectionUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.selectionUpdateScheduled = false
                self.onSelectionChange?(self.currentSelection)
            }
        }

        @objc private func visiblePagesDidChange() {
            refreshHighlightColors(redrawAnnotations: false)
            if drawingOverlay.superview != nil { drawingOverlay.viewDidScrollOrLayout() }
            updateCommentPosition()
        }

        func refreshHighlightColors(redrawAnnotations: Bool) {
            for page in visiblePages {
                var recolored = false
                for annotation in page.annotations {
                    guard let color = PDFMarkup.highlightColor(for: annotation, dark: usesDarkHighlightColors),
                          annotation.color != color else { continue }
                    annotation.color = color
                    recolored = true
                }
                if recolored || redrawAnnotations { annotationsChanged(on: page) }
            }
        }

        func useOverlayScrollbars() {
            guard let scrollView = documentView?.enclosingScrollView,
                  scrollView.scrollerStyle != .overlay else { return }
            scrollView.scrollerStyle = .overlay
        }

        func updateScale() {
            guard let document, let firstPage = document.page(at: 0), bounds.width > 64 else { return }

            var pagesWidth = firstPage.bounds(for: .cropBox).width
            var maximumWidth: CGFloat = 680
            let showsSpread = displayMode == .twoUp || displayMode == .twoUpContinuous
            if showsSpread, document.pageCount > 1, let secondPage = document.page(at: 1) {
                pagesWidth += secondPage.bounds(for: .cropBox).width
                maximumWidth *= 2
            }
            guard pagesWidth > 0 else { return }

            let fitWidth = min(maximumWidth, bounds.width - 64)
            let targetScale = fitWidth / pagesWidth * CGFloat(zoomPercent) / 100
            let scale = min(maxScaleFactor, max(minScaleFactor, targetScale))
            if abs(scaleFactor - scale) > 0.001 {
                scaleFactor = scale
            }
        }

        func goKeepingZoom(to destination: PDFDestination) {
            guard let target = destination.copy() as? PDFDestination else { return }
            target.zoom = scaleFactor
            go(to: target)
        }

        func highlight(_ matches: [PDFSearchMatch], selectedMatchID: PDFSearchMatch.ID?) {
            searchHighlight.matches = matches
            searchHighlight.selectedMatchID = selectedMatchID
            if matches.isEmpty {
                searchHighlight.removeFromSuperview()
            } else {
                if searchHighlight.superview == nil {
                    searchHighlight.frame = bounds
                    addSubview(searchHighlight, positioned: .above, relativeTo: nil)
                }
                searchHighlight.needsDisplay = true
            }
            let needsScrollUpdates = isActive || !matches.isEmpty || commentAnchor != nil || commentsMode ||
                (drawingOverlay.superview != nil && !drawingOverlay.isHidden)
            observeScrollPosition(needsScrollUpdates ? documentView?.enclosingScrollView?.contentView : nil)
        }

        private func observeScrollPosition(_ clipView: NSClipView?) {
            guard clipView !== observedClipView else { return }
            let center = NotificationCenter.default
            if let observedClipView {
                center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observedClipView)
            }
            observedClipView = clipView
            if let clipView {
                clipView.postsBoundsChangedNotifications = true
                center.addObserver(self, selector: #selector(scrollPositionDidChange),
                                   name: NSView.boundsDidChangeNotification, object: clipView)
            }
        }

        @objc private func scrollPositionDidChange() {
            searchHighlight.needsDisplay = true
            if drawingOverlay.superview != nil { drawingOverlay.viewDidScrollOrLayout() }
            updateCommentPosition()
            scheduleViewportUpdate()
        }

        @objc private func pageDidChange() {
            searchHighlight.needsDisplay = true
            scheduleViewportUpdate()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.initialPage == nil, let document = self.document,
                      let page = self.currentPage else { return }
                let index = document.index(for: page)
                if (0..<document.pageCount).contains(index) {
                    self.onPageChange?(index + 1)
                }
            }
        }

        private func scheduleViewportUpdate() {
            guard isActive, window != nil, initialPage == nil, !viewportUpdateScheduled else { return }
            viewportUpdateScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.viewportUpdateScheduled = false
                guard self.isActive, let document = self.document, let destination = self.currentDestination,
                      let page = destination.page else { return }
                let index = document.index(for: page)
                let point = destination.point
                guard (0..<document.pageCount).contains(index), point.x.isFinite, point.y.isFinite else { return }
                let roundedPoint = CGPoint(x: point.x.rounded(), y: point.y.rounded())
                self.onViewportChange?(.init(page: index + 1, point: roundedPoint))
            }
        }
    }

    private final class SearchHighlightView: NSView {
        private weak var pdfView: PDFView?
        var matches: [PDFSearchMatch] = []
        var selectedMatchID: PDFSearchMatch.ID?

        init(pdfView: PDFView) {
            self.pdfView = pdfView
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let pdfView, let document = pdfView.document else { return }

            let otherMatches = NSBezierPath()
            let selectedMatch = NSBezierPath()
            for page in pdfView.visiblePages {
                let pageIndex = document.index(for: page)
                guard (0..<document.pageCount).contains(pageIndex) else { continue }
                let start = firstMatchIndex(onOrAfter: pageIndex)
                let end = firstMatchIndex(onOrAfter: pageIndex + 1)
                for match in matches[start..<end] {
                    let path = match.id == selectedMatchID ? selectedMatch : otherMatches
                    for bounds in match.bounds {
                        let rect = convert(pdfView.convert(bounds, from: page), from: pdfView)
                        if rect.intersects(dirtyRect) {
                            path.appendRoundedRect(rect, xRadius: 2, yRadius: 2)
                        }
                    }
                }
            }
            NSColor.systemYellow.withAlphaComponent(0.40).setFill()
            otherMatches.fill()
            NSColor.systemTeal.withAlphaComponent(0.45).setFill()
            selectedMatch.fill()
        }

        private func firstMatchIndex(onOrAfter pageIndex: Int) -> Int {
            // The search index returns matches in page order.
            var start = matches.startIndex
            var end = matches.endIndex
            while start < end {
                let middle = start + (end - start) / 2
                if matches[middle].pageIndex < pageIndex {
                    start = middle + 1
                } else {
                    end = middle
                }
            }
            return start
        }
    }
}

struct PDFPasswordSheet: View {
    let filename: String
    let unlock: (String) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var showsError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Unlock PDF")
                .font(.headline)
            Text("Enter the password for “\(filename)”.")
            SecureField("Password", text: $password)
            if showsError {
                Text("Incorrect password.")
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Unlock") { showsError = !unlock(password) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 360)
    }
}
