import PDFKit
import SwiftUI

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
    @AppStorage(SettingsKey.commentBubbles) private var showsCommentBubbles = true
    let document: PDFDocument
    let drawingTab: OpenedDocument
    let drawingSession: PDFDrawingSession
    let drawingBlockedByComment: Bool
    let zoomPercent: Int
    let onZoomChange: (Int) -> Void
    let displayMode: PDFDisplayMode
    let isActive: Bool
    let overlayRegions: WorkspaceOverlayRegions
    let layoutRevision: Int
    let annotationRevision: Int
    let pageJump: PDFPageJump?
    let searchMatches: [PDFSearchMatch]
    let selectedMatchID: PDFSearchMatch.ID?
    let selectionDismissal: UUID?
    let showsTextSelectionMenu: Bool
    let commentsMode: Bool
    let toggleComments: () -> Void
    let onCommentIndex: ([CommentMarker]) -> Void
    let commentAnchor: PDFCommentAnchor?
    let commentCardFrame: CGRect?
    let emphasizedComment: CommentMarker?
    let onSelectionChange: (PDFSelection?) -> Void
    let onSelectionMenuAnchorChange: (CGRect?) -> Void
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
        view.backgroundColor = context.environment.workspaceStyled ?
            WorkspaceColors(dark: context.environment.colorScheme == .dark).canvas : .underPageBackgroundColor
        view.overlayRegions = overlayRegions
        overlayRegions.registerPDF(view)
        if view.isActive && !isActive { view.resetSelectionMenu() }
        view.isActive = isActive
        view.sourceTextEnabled = drawingTab.capabilities.sourceText
        view.selectionMenuEnabled = showsTextSelectionMenu && view.sourceTextEnabled && !drawingSession.enabled && commentAnchor == nil
        if !view.selectionMenuEnabled { view.resetSelectionMenu() }
        if !view.isMagnifying && !view.zoomPublishScheduled { view.zoomPercent = CGFloat(zoomPercent) }
        view.onZoomChange = onZoomChange
        let dark = context.environment.colorScheme == .dark
        let appearanceChanged = view.usesDarkHighlightColors != dark
        view.usesDarkHighlightColors = dark
        let isOpeningDocument = view.document !== document
        if isOpeningDocument {
            view.resetSelectionMenu()
            view.document = document
        }
        let currentPage = $currentPage
        view.onPageChange = { currentPage.wrappedValue = $0 }
        view.onViewportChange = onViewportChange
        view.onSelectionChange = onSelectionChange
        view.onSelectionMenuAnchorChange = onSelectionMenuAnchorChange
        view.showsCommentBubbles = showsCommentBubbles && isActive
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
            view.resetSelectionMenu()
            view.clearSelection()
        }
        let modeChanged = view.displayMode != displayMode
        let layoutChanged = view.layoutRevision != layoutRevision
        let destination = modeChanged || layoutChanged ? view.currentDestination : nil
        if modeChanged || layoutChanged { view.hideSelectionMenu() }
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
            view.hideSelectionMenu()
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
                                  commentBlocked: drawingBlockedByComment,
                                  onOpenComment: onCommentOpen)
        view.refreshCommentIndex()
        view.updateCommentPosition()
    }

    static func dismantleNSView(_ view: DocumentView, coordinator: ()) {
        view.stopMonitoringInput()
        view.stopVectorDisplay()
    }

    final class DocumentView: PDFView {
        private struct SelectionPress {
            let eventNumber: Int
            var lastPointerEvent: NSEvent
            var changed = false
        }

        var isActive = false
        var sourceTextEnabled = true

        override var displayMode: PDFDisplayMode {
            get { super.displayMode }
            set { super.displayMode = sourceTextEnabled ? newValue : .singlePage }
        }
        override func selectAll(_ sender: Any?) {
            if sourceTextEnabled { super.selectAll(sender) }
        }
        override func copy(_ sender: Any?) {
            if sourceTextEnabled { super.copy(sender) }
        }
        var overlayRegions: WorkspaceOverlayRegions?
        var zoomPercent: CGFloat = 100
        var isMagnifying = false
        var onZoomChange: ((Int) -> Void)?
        fileprivate var zoomPublishScheduled = false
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
        var selectionMenuEnabled = false
        var onSelectionMenuAnchorChange: ((CGRect?) -> Void)?
        var commentsMode = false
        var toggleComments: (() -> Void)?
        var onCommentIndex: (([CommentMarker]) -> Void)?
        private var emphasizedComment: CommentMarker?
        var showsCommentBubbles = false
        private var markersByPage: [ObjectIdentifier: [CommentMarker]] = [:]
        private final class CommentBubble: NSButton {
            var marker: CommentMarker?
        }
        private var bubbles: [String: CommentBubble] = [:]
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
        private var selectionPress: SelectionPress?
        private var selectionMenuAnchor: CGRect? {
            didSet {
                guard oldValue != selectionMenuAnchor else { return }
                let anchor = selectionMenuAnchor
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.selectionMenuAnchor == anchor else { return }
                    self.onSelectionMenuAnchorChange?(anchor)
                }
            }
        }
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
            let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                                                 .rightMouseDown, .magnify]
            inputMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                if event.type == .leftMouseDown || event.type == .rightMouseDown {
                    self.trackSelectionPress(event)
                    return event
                }
                if event.type == .leftMouseDragged {
                    self.recordSelectionPointer(event)
                    return event
                }
                if event.type == .leftMouseUp, let press = self.selectionPress {
                    self.recordSelectionPointer(event)
                    DispatchQueue.main.async { [weak self] in
                        self?.finishSelectionPress(press.eventNumber)
                    }
                }
                guard self.isActive else { return event }
                if event.type == .magnify, self.overlayRegions?.contains(windowPoint: event.locationInWindow, window: event.window) == true { return event }
                if event.type == .magnify {
                    guard self.isMagnifying || self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                    self.magnify(with: event)
                    return nil
                }
                if event.type == .keyDown {
                    return self.handleArrowKey(event) ? nil : event
                }
                if let id = self.commentAnchor?.id, self.isOutsidePDF(at: event.locationInWindow) {
                    DispatchQueue.main.async { [weak self] in self?.onClickOutsidePDF?(id) }
                }
                return event
            }
        }

        private func isOutsidePDF(at windowPoint: CGPoint) -> Bool {
            if overlayRegions?.contains(windowPoint: windowPoint, window: window) == true { return true }
            let point = convert(windowPoint, from: nil)
            let overlayPoint = CGPoint(x: point.x - bounds.minX,
                                       y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y)
            if commentCardFrame?.contains(overlayPoint) == true { return false }
            return !bounds.contains(point) || page(for: point, nearest: false) == nil
        }

        func stopMonitoringInput() {
            isMagnifying = false
            resetSelectionMenu()
            if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
            inputMonitor = nil
        }

        private func handleArrowKey(_ event: NSEvent) -> Bool {
            guard !(window?.firstResponder is NSText),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }

            let direction: CGFloat
            switch event.specialKey {
            case .upArrow: direction = -1
            case .downArrow: direction = 1
            default: return false
            }

            if displayMode == .singlePage || displayMode == .twoUp {
                if direction < 0 {
                    goToPreviousPage(nil)
                } else {
                    goToNextPage(nil)
                }
                return true
            }

            guard let scrollView = documentView?.enclosingScrollView else { return false }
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
            positionCommentBubbles()
            updateCommentPosition()
        }

        func updateDrawingOverlay(tab: OpenedDocument, session: PDFDrawingSession, active: Bool, commentBlocked: Bool,
                                  onOpenComment: @escaping (PDFComment) -> Void) {
            if drawingOverlay.superview == nil {
                drawingOverlay.frame = bounds
                addSubview(drawingOverlay, positioned: .above, relativeTo: nil)
            }
            observeScrollPosition(documentView?.enclosingScrollView?.contentView)
            drawingOverlay.update(tab: tab, session: session, active: active, commentBlocked: commentBlocked,
                                  onOpenComment: onOpenComment)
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
            defer { recordSelectionPointer(window?.currentEvent) }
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
            let point = click.location(in: self)
            guard !bubbles.values.contains(where: { $0.frame.contains(point) }) else { return }
            openTextComment(at: point)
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
            let menu = sourceTextEnabled ? (super.menu(for: event)?.copy() as? NSMenu ?? NSMenu()) : NSMenu()
            if !sourceTextEnabled {
                menu.autoenablesItems = false
                for title in ["Copy", "Select All", "Find in This PDF", "Two Pages", "Continuous Scrolling"] {
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    item.toolTip = "This option requires PDF content."
                    menu.addItem(item)
                }
            }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let item = NSMenuItem(title: commentsMode ? "Hide Comments" : "View Comments",
                                  action: #selector(toggleCommentMenu), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            return menu
        }

        @objc private func toggleCommentMenu() { toggleComments?() }

        func refreshCommentIndex() {
            positionCommentBubbles()
            guard commentsMode || showsCommentBubbles, !commentIndexUpdateScheduled,
                  indexedDocument !== document || indexedRevision != annotationRevision else { return }
            commentIndexUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.commentIndexUpdateScheduled = false
                guard self.commentsMode || self.showsCommentBubbles, let document = self.document else { return }
                if self.indexedDocument !== document || self.indexedRevision != self.annotationRevision {
                    self.indexedDocument = document
                    self.indexedRevision = self.annotationRevision
                    let markers = CommentMarker.index(document)
                    self.markersByPage = Dictionary(grouping: markers) { ObjectIdentifier($0.page) }
                    self.onCommentIndex?(markers)
                    self.positionCommentBubbles()
                }
            }
        }

        private func positionCommentBubbles() {
            var remaining = Set(bubbles.keys)
            defer {
                for id in remaining { bubbles.removeValue(forKey: id)?.removeFromSuperview() }
            }
            guard showsCommentBubbles, indexedDocument === document, indexedRevision == annotationRevision,
                  !markersByPage.isEmpty else { return }

            var occupied: [CGRect] = []
            for page in visiblePages {
                for marker in markersByPage[ObjectIdentifier(page)] ?? [] {
                    guard let last = marker.textBounds.last else { continue }
                    let line = convert(last, from: page)
                    guard bounds.intersects(line) else { continue }
                    let button = bubbles[marker.id] ?? makeCommentBubble()
                    if button.marker?.number != marker.number {
                        button.attributedTitle = NSAttributedString(string: String(marker.number), attributes: [
                            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                            .foregroundColor: NSColor.white
                        ])
                        button.setAccessibilityLabel("Open comment \(marker.number)")
                    }
                    button.marker = marker
                    let width = max(22, ceil(button.attributedTitle.size().width) + 10)
                    var frame = CGRect(x: line.maxX + 3, y: line.midY - 11, width: width, height: 22)
                    if frame.maxX > bounds.maxX { frame.origin.x = max(bounds.minX, line.minX - width - 3) }
                    frame.origin.y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
                    while occupied.contains(where: { $0.intersects(frame) }) {
                        frame.origin.y += isFlipped ? 24 : -24
                    }
                    occupied.append(frame)
                    if button.frame != frame { button.frame = frame }
                    if button.superview == nil { addSubview(button, positioned: .above, relativeTo: nil) }
                    bubbles[marker.id] = button
                    remaining.remove(marker.id)
                }
            }
        }

        private func makeCommentBubble() -> CommentBubble {
            let button = CommentBubble(frame: .zero)
            button.target = self
            button.action = #selector(openBubble(_:))
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.backgroundColor = NSColor(srgbRed: 0.44, green: 0.71, blue: 1, alpha: 1).cgColor
            button.layer?.cornerRadius = 11
            button.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            button.layer?.borderColor = NSColor.white.cgColor
            button.layer?.borderWidth = 0.8
            return button
        }

        @objc private func openBubble(_ sender: NSButton) {
            guard let marker = (sender as? CommentBubble)?.marker else { return }
            clearSelection()
            onCommentOpen?(.note(marker.annotation, page: marker.page, bounds: marker.bounds))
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

        private func trackSelectionPress(_ event: NSEvent) {
            selectionPress = nil
            let location = event.locationInWindow
            if overlayRegions?.textSelectionMenu?.contains(windowPoint: location, in: window) == true { return }
            hideSelectionMenu()
            guard event.type == .leftMouseDown, selectionMenuEnabled,
                  !event.modifierFlags.contains(.control),
                  overlayRegions?.contains(windowPoint: location, window: window) != true else { return }
            let point = convert(location, from: nil)
            if bounds.contains(point), page(for: point, nearest: false) != nil {
                selectionPress = SelectionPress(eventNumber: event.eventNumber, lastPointerEvent: event)
            }
        }

        private func recordSelectionPointer(_ event: NSEvent?) {
            guard let event, let press = selectionPress, event.window === window,
                  press.lastPointerEvent.type != .leftMouseUp, event.timestamp >= press.lastPointerEvent.timestamp,
                  event.type == .leftMouseDragged || event.type == .leftMouseUp else { return }
            selectionPress?.lastPointerEvent = event
        }

        private func checkForSelectionRelease(_ eventNumber: Int) {
            // PDFKit can consume mouse-up during tracking before the local event monitor sees it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                guard let self, self.selectionPress?.eventNumber == eventNumber, self.window != nil else { return }
                self.recordSelectionPointer(self.window?.currentEvent)
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    self.finishSelectionPress(eventNumber)
                } else {
                    self.checkForSelectionRelease(eventNumber)
                }
            }
        }

        private func finishSelectionPress(_ eventNumber: Int) {
            guard let press = selectionPress, press.eventNumber == eventNumber else { return }
            selectionPress = nil
            guard press.changed, isActive, selectionMenuEnabled, let window,
                  let workspace = overlayRegions?.workspace, workspace.window === window,
                  let selection = currentSelection, let text = selection.string,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

            let point = convert(press.lastPointerEvent.locationInWindow, from: nil)
            guard let anchor = selectionAnchor(for: selection, near: point) else { return }
            let first = workspace.convert(anchor.origin, from: self)
            let last = workspace.convert(CGPoint(x: anchor.minX, y: anchor.maxY), from: self)
            onSelectionChange?(selection)
            selectionMenuAnchor = CGRect(x: first.x, y: min(first.y, last.y), width: 0, height: abs(first.y - last.y))
        }

        private func selectionAnchor(for selection: PDFSelection, near point: CGPoint) -> CGRect? {
            let releasePage = page(for: point, nearest: true)
            let visible = Set(visiblePages)
            // Choose the line across the text direction first. Near the end of a short wrapped line,
            // the line above can otherwise be closer just because it extends farther across the page.
            let candidates = selection.selectionsByLine().compactMap { line -> (anchor: CGRect, rank: (Int, CGFloat, CGFloat))? in
                guard let page = line.pages.first, visible.contains(page) else { return nil }
                let rect = convert(line.bounds(for: page), from: page).intersection(bounds)
                guard !rect.isEmpty else { return nil }
                let x = min(max(point.x, rect.minX), rect.maxX)
                let y = min(max(point.y, rect.minY), rect.maxY)
                let dx = abs(point.x - x)
                let dy = abs(point.y - y)
                let rotated = !page.rotation.isMultiple(of: 180)
                let anchor = CGRect(x: x, y: rotated ? y : rect.minY, width: 0, height: rotated ? 0 : rect.height)
                return (anchor, (page === releasePage ? 0 : 1, rotated ? dx : dy, rotated ? dy : dx))
            }
            return candidates.min { $0.rank < $1.rank }?.anchor
        }

        func hideSelectionMenu() { selectionMenuAnchor = nil }

        func resetSelectionMenu() {
            selectionPress = nil
            hideSelectionMenu()
        }

        @objc private func selectionDidChange() {
            if let press = selectionPress {
                recordSelectionPointer(window?.currentEvent)
                if !press.changed {
                    selectionPress?.changed = true
                    checkForSelectionRelease(press.eventNumber)
                }
            } else {
                hideSelectionMenu()
            }
            guard !selectionUpdateScheduled else { return }
            selectionUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.selectionUpdateScheduled = false
                if !self.sourceTextEnabled, self.currentSelection != nil { self.clearSelection() }
                self.onSelectionChange?(self.sourceTextEnabled ? self.currentSelection : nil)
            }
        }

        @objc private func visiblePagesDidChange() {
            refreshHighlightColors(redrawAnnotations: false)
            if drawingOverlay.superview != nil { drawingOverlay.viewDidScrollOrLayout() }
            positionCommentBubbles()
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

        override func magnify(with event: NSEvent) {
            isMagnifying = true
            magnify(by: event.magnification, at: convert(event.locationInWindow, from: nil))
            isMagnifying = !event.phase.isEmpty && !event.phase.contains(.ended) && !event.phase.contains(.cancelled)
        }

        func magnify(by amount: CGFloat, at location: CGPoint) {
            guard amount.isFinite, let page = page(for: location, nearest: true) else { return }
            hideSelectionMenu()
            let anchor = convert(location, to: page)
            let clip = documentView?.enclosingScrollView?.contentView
            let cursor = clip.map { $0.convert(location, from: self) }
            let offset = clip.flatMap { clip in cursor.map { CGPoint(x: $0.x - clip.bounds.minX, y: $0.y - clip.bounds.minY) } }
            // Keep fractional gesture deltas until the gesture ends; the toolbar stores whole percentages.
            zoomPercent = min(400, max(50, zoomPercent * max(0.01, 1 + amount)))
            updateScale()
            layoutDocumentView()
            if let clip, let offset {
                let point = clip.convert(convert(anchor, from: page), from: self)
                var proposed = clip.bounds
                proposed.origin = CGPoint(x: point.x - offset.x, y: point.y - offset.y)
                clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
                documentView?.enclosingScrollView?.reflectScrolledClipView(clip)
            }
            guard !zoomPublishScheduled else { return }
            zoomPublishScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.zoomPublishScheduled = false
                self.onZoomChange?(Int(self.zoomPercent.rounded()))
            }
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
            let targetScale = (sourceTextEnabled ? fitWidth / pagesWidth : 1) * CGFloat(zoomPercent) / 100
            let scale = min(maxScaleFactor, max(minScaleFactor, targetScale))
            if abs(scaleFactor - scale) > 0.001 {
                hideSelectionMenu()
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
            hideSelectionMenu()
            searchHighlight.needsDisplay = true
            if drawingOverlay.superview != nil { drawingOverlay.viewDidScrollOrLayout() }
            positionCommentBubbles()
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
