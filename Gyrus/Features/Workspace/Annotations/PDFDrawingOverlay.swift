import AppKit
import PDFKit

final class PDFDrawingOverlay: NSView {
    private struct Hit {
        let annotation: PDFAnnotation
        let drawing: PDFDrawing
    }

    private enum Operation {
        case create(PDFDrawing.Kind)
        case move([PDFDrawing])
        case resize(PDFDrawing, handle: Int)
        case marquee([PDFDrawing])
        case erase
    }

    private struct Gesture {
        let page: PDFPage
        let start: CGPoint
        let operation: Operation
        var points: [CGPoint] = []
        var pressures: [CGFloat] = []
        var preview: [PDFDrawing] = []
        var erased: Set<UUID> = []
        var marquee: CGRect?
    }

    private weak var pdfView: PDFView?
    private weak var tab: OpenedDocument?
    private var acceptsDrawingInput = false
    private var session: PDFDrawingSession?
    private var commentBlocked = false
    private var onOpenComment: ((PDFComment) -> Void)?
    private var gesture: Gesture?
    private var pendingLine: (page: PDFPage, points: [CGPoint])?
    private var panOrigin: CGPoint?
    private var panStart: CGPoint?
    private var spaceDown = false
    private var cache: [PDFPage: [Hit]] = [:]
    private var revision: Int?
    private var focusToken: UUID?
    private var previewCancellation: UUID?

    init(pdfView: PDFView) {
        self.pdfView = pdfView
        super.init(frame: pdfView.bounds)
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { pdfView?.isFlipped ?? false }

    func update(tab: OpenedDocument, session: PDFDrawingSession, active: Bool, commentBlocked: Bool,
                onOpenComment: @escaping (PDFComment) -> Void) {
        let reset = self.tab !== tab || revision != tab.annotationRevision
        if self.tab !== tab { stopVectorDisplay() }
        self.tab = tab
        self.session = session
        if previewCancellation != session.previewCancellation {
            previewCancellation = session.previewCancellation
            gesture = nil
            pendingLine = nil
            endPan()
        }
        self.commentBlocked = commentBlocked
        self.onOpenComment = onOpenComment
        revision = tab.annotationRevision
        if reset { cache.removeAll() }

        let enabled = active && tab.canAnnotate && session.enabled
        acceptsDrawingInput = enabled
        isHidden = false
        if session.tool != .line || reset { pendingLine = nil }
        if !enabled || commentBlocked || session.textEdit != nil {
            pendingLine = nil
            gesture = nil
            endPan()
            spaceDown = false
        }
        if enabled, !commentBlocked, session.textEdit == nil, focusToken != session.focusCanvas {
            focusToken = session.focusCanvas
            window?.makeFirstResponder(self)
        } else if !enabled {
            focusToken = nil
            if window?.firstResponder === self { window?.makeFirstResponder(pdfView) }
        }
        syncVectorDisplay()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
        updateTextFrame()
    }

    override func resignFirstResponder() -> Bool {
        spaceDown = false
        endPan()
        window?.invalidateCursorRects(for: self)
        return super.resignFirstResponder()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard acceptsDrawingInput, !commentBlocked, session?.textEdit == nil else { return nil }
        return super.hitTest(point)
    }

    override func resetCursorRects() {
        guard acceptsDrawingInput, !commentBlocked, let session, session.textEdit == nil else { return }
        let cursor: NSCursor
        if session.pendingSignature != nil {
            cursor = .crosshair
        } else if panStart != nil {
            cursor = .closedHand
        } else if spaceDown || session.tool == .hand {
            cursor = .openHand
        } else {
            switch session.tool {
            case .select: cursor = .arrow
            case .text: cursor = .iBeam
            default: cursor = .crosshair
            }
        }
        addCursorRect(bounds, cursor: cursor)
        if session.tool == .select, !spaceDown, let page = session.selectedPage,
           session.selection.count == 1, let drawing = session.selection.first {
            for point in handlePoints(for: drawing) {
                let rect = handleRect(at: viewPoint(point, on: page), size: 12).intersection(bounds)
                if !rect.isEmpty { addCursorRect(rect, cursor: .crosshair) }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let session, let pdfView else { return }
        window?.makeFirstResponder(self)
        let location = convert(event.locationInWindow, from: nil)
        if session.tool == .hand || spaceDown {
            panStart = event.locationInWindow
            panOrigin = scrollView?.contentView.bounds.origin
            NSCursor.closedHand.set()
            return
        }
        guard let page = pdfView.page(for: location, nearest: false) else {
            if session.tool == .select { session.select([], on: nil) }
            return
        }
        let point = pagePoint(location, on: page)
        guard page.bounds(for: pdfView.displayBox).insetBy(dx: -0.01, dy: -0.01).contains(point) else { return }
        if let png = session.pendingSignature, let image = NSImage(data: png) {
            let area = page.bounds(for: pdfView.displayBox)
            let width = min(180, area.width)
            let height = min(area.height, width * image.size.height / max(1, image.size.width))
            let adjustedWidth = height * image.size.width / max(1, image.size.height)
            let x = min(max(point.x - adjustedWidth / 2, area.minX), area.maxX - adjustedWidth)
            let y = min(max(point.y - height / 2, area.minY), area.maxY - height)
            let drawing = PDFDrawing(kind: .signature, style: .init(),
                                     points: [CGPoint(x: x, y: y), CGPoint(x: x + adjustedWidth, y: y + height)],
                                     signaturePNG: png)
            if tab?.editDrawings(on: page, putting: [drawing], title: "Place Signature") == true {
                session.pendingSignature = nil
                session.select([drawing], on: page)
            }
            needsDisplay = true
            return
        }
        switch session.tool {
        case .select:
            let hit = hitTestDrawing(at: point, on: page)
            if hit == nil, !event.modifierFlags.contains(.shift), openPageNote(at: point, on: page) { return }
            startSelection(at: point, location: location, on: page, hit: hit, event: event)
        case .note:
            let area = page.bounds(for: pdfView.displayBox)
            let size = CGSize(width: min(220, area.width), height: min(220, area.height))
            let x = min(max(point.x, area.minX), area.maxX - size.width)
            let y = min(max(point.y - size.height, area.minY), area.maxY - size.height)
            let drawing = PDFDrawing(kind: .note, style: session.style(for: .note),
                                     points: [CGPoint(x: x, y: y), CGPoint(x: x + size.width, y: y + size.height)],
                                     createdAt: Date())
            session.textDraft = ""
            session.textEdit = .init(page: page, drawing: drawing, isNew: true)
            session.select([], on: nil)
        case .text:
            let area = page.bounds(for: pdfView.displayBox)
            let size = CGSize(width: max(1, area.maxX - point.x), height: min(24, area.height))
            let x = point.x
            let y = point.y - size.height
            let drawing = PDFDrawing(kind: .text, style: session.style(for: .text),
                                     points: [CGPoint(x: x, y: y), CGPoint(x: x + size.width, y: y + size.height)])
            session.textDraft = ""
            session.textEdit = .init(page: page, drawing: drawing, isNew: true)
        case .eraser:
            let hits = hits(on: page).filter {
                $0.drawing.contains(point, tolerance: 5 / max(pdfView.scaleFactor, 0.01))
            }
            gesture = Gesture(page: page, start: point, operation: .erase,
                              points: [point], erased: Set(hits.map { $0.drawing.id }))
        case .pen, .highlighter, .line, .arrow, .rectangle, .ellipse, .diamond:
            guard let kind = session.tool.kind else { return }
            if pendingLine?.page !== page { pendingLine = nil }
            let start = pendingLine?.points.last ?? point
            gesture = Gesture(page: page, start: start, operation: .create(kind), points: [point],
                              pressures: [penPressure(event, fallback: 0.6)])
        case .hand:
            break
        }
        needsDisplay = true
    }

    private func openPageNote(at point: CGPoint, on page: PDFPage) -> Bool {
        guard let note = page.annotation(at: point), note.type == "Text",
              note.contents?.isEmpty == false else { return false }
        onOpenComment?(.note(note, page: page, bounds: note.bounds))
        return true
    }

    private func startSelection(at point: CGPoint, location: CGPoint, on page: PDFPage, hit: Hit?, event: NSEvent) {
        guard let session else { return }
        let previous = session.selectedPage === page ? session.selection : []
        let extend = event.modifierFlags.contains(.shift)
        if !extend, previous.count == 1, let drawing = previous.first,
           let handle = handlePoints(for: drawing).firstIndex(where: {
               handleRect(at: viewPoint($0, on: page), size: 12).contains(location)
           }) {
            gesture = Gesture(page: page, start: point, operation: .resize(drawing, handle: handle))
        } else if let hit {
            if event.modifierFlags.contains(.command), let link = hit.drawing.link, let url = URL(string: link) {
                NSWorkspace.shared.open(url)
                return
            }
            if event.modifierFlags.contains(.command), PDFMarkup.commentText(in: hit.annotation) != nil {
                onOpenComment?(.note(hit.annotation, page: page, bounds: hit.annotation.bounds))
                return
            }
            if event.clickCount == 2, hit.drawing.kind == .text || hit.drawing.kind == .note {
                session.select([hit.drawing], on: page)
                session.textDraft = hit.drawing.text
                session.textEdit = .init(page: page, drawing: hit.drawing, isNew: false)
                return
            }
            let alreadySelected = previous.contains { $0.id == hit.drawing.id }
            let drawings: [PDFDrawing]
            if extend {
                drawings = alreadySelected ? previous.filter { $0.id != hit.drawing.id } : previous + [hit.drawing]
            } else {
                drawings = alreadySelected ? previous : [hit.drawing]
            }
            session.select(drawings, on: page)
            if !drawings.isEmpty { gesture = Gesture(page: page, start: point, operation: .move(drawings)) }
        } else {
            if !extend { session.select([], on: nil) }
            gesture = Gesture(page: page, start: point, operation: .marquee(extend ? previous : []))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let panStart, let panOrigin, let scrollView {
            let clip = scrollView.contentView
            var proposed = clip.bounds
            proposed.origin.x = panOrigin.x - (event.locationInWindow.x - panStart.x)
            proposed.origin.y = panOrigin.y - (event.locationInWindow.y - panStart.y) * (clip.isFlipped ? -1 : 1)
            clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
            scrollView.reflectScrolledClipView(clip)
            return
        }
        updateGesture(with: event)
    }

    private func updateGesture(with event: NSEvent) {
        guard var gesture, let session, let pdfView else { return }
        let page = gesture.page
        let area = page.bounds(for: pdfView.displayBox)
        var point = pagePoint(convert(event.locationInWindow, from: nil), on: page)
        point = clamped(point, to: area)
        let constrain = event.modifierFlags.contains(.shift)
        switch gesture.operation {
        case .create(let kind):
            if kind.isInk {
                if let last = gesture.points.last,
                   hypot(last.x - point.x, last.y - point.y) >= 1 / max(pdfView.scaleFactor, 0.01) {
                    let distance = hypot(last.x - point.x, last.y - point.y) * pdfView.scaleFactor
                    let prior = gesture.pressures.last ?? 0.6
                    let simulated = min(1, max(0.35, 1.12 - distance / 48))
                    gesture.pressures.append(penPressure(event, fallback: prior * 0.55 + simulated * 0.45))
                    gesture.points.append(point)
                }
                let samples: [CGPoint]
                if gesture.points.count == 1, gesture.start == point {
                    let offset: CGFloat = point.x + 0.1 <= area.maxX ? 0.1 : -0.1
                    samples = [point, CGPoint(x: point.x + offset, y: point.y)]
                } else {
                    samples = gesture.points.count == 1 ? [gesture.start, point] : gesture.points
                }
                gesture.preview = [PDFDrawing(kind: kind, style: session.style(for: kind), points: samples,
                                              pressureSamples: gesture.pressures)]
            } else {
                let endpoint = constrain ? snapped(point, from: gesture.start, kind: kind, in: area) : point
                gesture.preview = [PDFDrawing(kind: kind, style: session.style(for: kind),
                                              points: (pendingLine?.points ?? [gesture.start]) + [endpoint])]
            }
        case .move(let drawings):
            let bounds = drawings.reduce(CGRect.null) { $0.union($1.bounds) }
            let dx = limitedTranslation(point.x - gesture.start.x, lower: area.minX - bounds.minX,
                                        upper: area.maxX - bounds.maxX)
            let dy = limitedTranslation(point.y - gesture.start.y, lower: area.minY - bounds.minY,
                                        upper: area.maxY - bounds.maxY)
            gesture.preview = drawings.map { $0.translated(by: CGSize(width: dx, height: dy)) }
        case .resize(let drawing, let handle):
            if drawing.kind.hasEndpoints {
                var next = drawing
                next.points[handle] = constrain ? snapped(point, from: next.points[handle == 0 ? 1 : handle - 1], kind: drawing.kind, in: area) : point
                gesture.preview = [next]
            } else {
                let opposite = handlePoints(for: drawing)[(handle + 2) % 4]
                var endpoint = point
                if drawing.kind == .signature {
                    let ratio = drawing.bounds.width / max(1, drawing.bounds.height)
                    let width = min(abs(point.x - opposite.x), abs(point.y - opposite.y) * ratio)
                    endpoint = CGPoint(x: opposite.x + (point.x >= opposite.x ? width : -width),
                                       y: opposite.y + (point.y >= opposite.y ? width / ratio : -width / ratio))
                }
                let target = rect(between: opposite, and: endpoint)
                if target.width >= 2, target.height >= 2 {
                    gesture.preview = [drawing.resized(from: drawing.bounds, to: target)]
                }
            }
        case .marquee:
            gesture.marquee = rect(between: gesture.start, and: point)
        case .erase:
            let last = gesture.points.last ?? gesture.start
            let tolerance = 5 / max(pdfView.scaleFactor, 0.01)
            let distance = hypot(last.x - point.x, last.y - point.y)
            let steps = max(1, Int(ceil(distance / tolerance)))
            let candidates = hits(on: page).filter {
                !gesture.erased.contains($0.drawing.id) &&
                    $0.drawing.bounds.insetBy(dx: -tolerance - $0.drawing.style.width / 2,
                                             dy: -tolerance - $0.drawing.style.width / 2)
                        .intersects(rect(between: last, and: point).insetBy(dx: -tolerance, dy: -tolerance))
            }
            for step in 1...steps {
                let fraction = CGFloat(step) / CGFloat(steps)
                let sample = CGPoint(x: last.x + (point.x - last.x) * fraction,
                                     y: last.y + (point.y - last.y) * fraction)
                for hit in candidates where hit.drawing.contains(sample, tolerance: tolerance) {
                    gesture.erased.insert(hit.drawing.id)
                }
            }
            gesture.points = [point]
        }
        self.gesture = gesture
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if panStart != nil {
            endPan()
            if spaceDown || session?.tool == .hand { NSCursor.openHand.set() }
            return
        }
        guard let session, let tab, gesture != nil else { return }
        updateGesture(with: event)
        guard let gesture else { return }
        self.gesture = nil
        let page = gesture.page
        switch gesture.operation {
        case .create(let kind):
            if let drawing = gesture.preview.first {
                if kind == .line, pendingLine != nil || max(drawing.bounds.width, drawing.bounds.height) < 2 {
                    var vertices = drawing.points
                    if vertices.count > 1, vertices[vertices.count - 2] == vertices.last {
                        vertices.removeLast()
                    }
                    pendingLine = (page, vertices)
                    if event.clickCount > 1 { finishPendingLine() }
                } else {
                    commit(drawing, on: page)
                }
            }
        case .move, .resize:
            if tab.editDrawings(on: page, putting: gesture.preview, title: { if case .move = gesture.operation { return "Move Annotations" }; return "Resize Annotation" }()) {
                session.select(gesture.preview, on: page)
            }
        case .marquee(let previous):
            if let marquee = gesture.marquee {
                let ids = Set(previous.map(\.id))
                let found = hits(on: page).map(\.drawing).filter {
                    !ids.contains($0.id) && marquee.intersects($0.annotationBounds)
                }
                session.select(previous + found, on: page)
            }
        case .erase:
            tab.editDrawings(on: page, removing: gesture.erased, title: "Erase Annotations")
        }
        needsDisplay = true
    }

    private func penPressure(_ event: NSEvent, fallback: CGFloat) -> CGFloat {
        event.subtype == .tabletPoint ? max(0.15, CGFloat(event.pressure)) : fallback
    }

    private func commit(_ drawing: PDFDrawing, on page: PDFPage) {
        guard let session,
              drawing.kind.isInk || max(drawing.bounds.width, drawing.bounds.height) >= 2,
              !drawing.kind.isShape || (drawing.bounds.width >= 2 && drawing.bounds.height >= 2),
              tab?.editDrawings(on: page, putting: [drawing], title: "Draw \(drawing.kind.rawValue.capitalized)") == true else { return }
        session.finishPlacement(of: drawing.kind)
        if session.tool == .select { session.select([drawing], on: page) }
    }

    private func finishPendingLine() {
        guard let pending = pendingLine, let session else { return }
        pendingLine = nil
        if pending.points.count >= 2 {
            commit(PDFDrawing(kind: .line, style: session.style(for: .line), points: pending.points), on: pending.page)
        }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        guard let session, session.textEdit == nil, !commentBlocked else {
            super.keyDown(with: event)
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty {
            if (event.keyCode == 36 || event.keyCode == 76), pendingLine != nil {
                finishPendingLine()
                return
            }
            if event.keyCode == 53 {
                if session.pendingSignature != nil {
                    session.pendingSignature = nil
                } else if gesture != nil || panStart != nil || pendingLine != nil {
                    gesture = nil
                    pendingLine = nil
                    endPan()
                } else if !session.selection.isEmpty {
                    session.select([], on: nil)
                } else {
                    session.close()
                }
                needsDisplay = true
                return
            }
            if event.keyCode == 49 {
                if gesture == nil {
                    spaceDown = true
                    if panStart == nil { NSCursor.openHand.set() }
                }
                return
            }
            if event.keyCode == 51 || event.keyCode == 117, !session.selection.isEmpty {
                deleteSelection()
                return
            }
            if let key = event.charactersIgnoringModifiers?.lowercased(),
               let tool = PDFDrawingTool.allCases.first(where: { $0.key == key }) {
                gesture = nil
                pendingLine = nil
                session.choose(tool)
                return
            }
        } else if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "d",
                  !session.selection.isEmpty {
            duplicateSelection()
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            spaceDown = false
            window?.invalidateCursorRects(for: self)
            if panStart == nil, session?.tool != .hand { NSCursor.arrow.set() }
        } else {
            super.keyUp(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        scrollView?.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        pdfView?.magnify(with: event)
    }

    func viewDidScrollOrLayout() {
        syncVectorDisplay()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
        updateTextFrame()
    }

    func stopVectorDisplay() {
        isHidden = true
        syncVectorDisplay()
    }

    private func syncVectorDisplay() {
        guard let pdfView, let tab else { return }
        if revision != tab.annotationRevision {
            revision = tab.annotationRevision
            cache.removeAll()
        }
        let visible = isHidden ? [] : Set(pdfView.visiblePages)
        cache = cache.filter { visible.contains($0.key) }
        let annotations = Set(visible.flatMap { hits(on: $0).map(\.annotation) })
        let changedPages = tab.setVectorDisplayedAnnotations(annotations)
        for page in changedPages where visible.contains(page) { pdfView.annotationsChanged(on: page) }
    }

    private func updateTextFrame() {
        guard let session, let edit = session.textEdit, let pdfView else { return }
        let rect = pdfView.convert(edit.drawing.bounds, from: edit.page).standardized
        let frame = CGRect(x: rect.minX - bounds.minX,
                           y: isFlipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY,
                           width: rect.width, height: rect.height)
        let scale = pdfView.scaleFactor
        if frame != session.textFrame || scale != session.textScale {
            DispatchQueue.main.async { [weak session] in
                guard session?.textEdit?.id == edit.id else { return }
                session?.textScale = scale
                session?.textFrame = frame
            }
        }
    }

    private func deleteSelection() {
        guard let session, let page = session.selectedPage else { return }
        if tab?.editDrawings(on: page, removing: Set(session.selection.map(\.id))) == true {
            session.select([], on: nil)
        }
    }

    private func duplicateSelection() {
        guard let session, let page = session.selectedPage, let pdfView else { return }
        let duplicates = session.makeDuplicates(in: page.bounds(for: pdfView.displayBox))
        if tab?.editDrawings(on: page, putting: duplicates, title: "Duplicate Annotations") == true { session.select(duplicates, on: page) }
    }

    private var scrollView: NSScrollView? { pdfView?.documentView?.enclosingScrollView }

    private func endPan() {
        panStart = nil
        panOrigin = nil
        window?.invalidateCursorRects(for: self)
    }

    private func pagePoint(_ point: CGPoint, on page: PDFPage) -> CGPoint {
        pdfView?.convert(point, to: page) ?? point
    }

    private func viewPoint(_ point: CGPoint, on page: PDFPage) -> CGPoint {
        pdfView?.convert(point, from: page) ?? point
    }

    private func hits(on page: PDFPage) -> [Hit] {
        if let cached = cache[page] { return cached }
        let hits = page.annotations.compactMap { annotation in
            PDFDrawing.read(annotation).map { Hit(annotation: annotation, drawing: $0) }
        }
        cache[page] = hits
        return hits
    }

    private func hitTestDrawing(at point: CGPoint, on page: PDFPage) -> Hit? {
        let tolerance = 5 / max(pdfView?.scaleFactor ?? 1, 0.01)
        return hits(on: page).last { $0.drawing.contains(point, tolerance: tolerance) }
    }

    private func handlePoints(for drawing: PDFDrawing) -> [CGPoint] {
        if drawing.kind.hasEndpoints { return drawing.points }
        let bounds = drawing.bounds
        return [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                CGPoint(x: bounds.maxX, y: bounds.maxY), CGPoint(x: bounds.minX, y: bounds.maxY)]
    }

    private func handleRect(at point: CGPoint, size: CGFloat) -> CGRect {
        CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
    }

    private func rect(between start: CGPoint, and end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(start.x - end.x), height: abs(start.y - end.y))
    }

    private func clamped(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX),
                y: min(max(point.y, bounds.minY), bounds.maxY))
    }

    private func snapped(_ point: CGPoint, from start: CGPoint, kind: PDFDrawing.Kind, in area: CGRect) -> CGPoint {
        let dx = point.x - start.x, dy = point.y - start.y
        let vector: CGVector
        if kind.hasEndpoints {
            let step = CGFloat.pi / 4
            let angle = (atan2(dy, dx) / step).rounded() * step
            vector = CGVector(dx: cos(angle) * hypot(dx, dy), dy: sin(angle) * hypot(dx, dy))
        } else {
            let side = min(abs(dx), abs(dy))
            vector = CGVector(dx: dx < 0 ? -side : side, dy: dy < 0 ? -side : side)
        }
        let xScale = vector.dx > 0 ? (area.maxX - start.x) / vector.dx :
            vector.dx < 0 ? (area.minX - start.x) / vector.dx : 1
        let yScale = vector.dy > 0 ? (area.maxY - start.y) / vector.dy :
            vector.dy < 0 ? (area.minY - start.y) / vector.dy : 1
        let scale = min(1, xScale, yScale)
        return CGPoint(x: start.x + vector.dx * scale, y: start.y + vector.dy * scale)
    }

    private func limitedTranslation(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
        min(max(value, min(0, lower)), max(0, upper))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let session, let pdfView, let tab, let context = NSGraphicsContext.current?.cgContext else { return }
        // A gesture preview replaces the saved appearance until it is committed or cancelled.
        let previewIDs = acceptsDrawingInput ? Set(gesture?.preview.map(\.id) ?? []) : []
        let colorPreview = acceptsDrawingInput ? session.colorPreview : []
        for page in pdfView.visiblePages {
            let pageFrame = pdfView.convert(page.bounds(for: pdfView.displayBox), from: page)
            guard pageFrame.intersects(dirtyRect) else { continue }
            context.saveGState()
            context.clip(to: pageFrame)
            context.concatenate(pageTransform(for: page))
            let editingID = acceptsDrawingInput ? session.textEdit?.drawing.id : nil
            for hit in hits(on: page) where tab.isVectorDisplayed(hit.annotation) {
                if gesture?.page === page, previewIDs.contains(hit.drawing.id) { continue }
                let editing = hit.drawing.id == editingID
                if editing && hit.drawing.kind != .note { continue }
                let preview = colorPreview.first { $0.id == hit.drawing.id }
                (preview ?? hit.drawing).drawAppearance(in: context, hidingText: editing)
            }
            context.restoreGState()
        }
        guard acceptsDrawingInput else { return }
        if let edit = session.textEdit, edit.isNew, edit.drawing.kind == .note {
            context.saveGState()
            context.concatenate(pageTransform(for: edit.page))
            edit.drawing.drawAppearance(in: context, hidingText: true)
            context.restoreGState()
        }
        if let gesture {
            let page = gesture.page
            context.saveGState()
            context.clip(to: pdfView.convert(page.bounds(for: pdfView.displayBox), from: page))
            for drawing in gesture.preview { drawPreview(drawing, on: page, in: context) }
            if !gesture.erased.isEmpty {
                for hit in hits(on: page) where gesture.erased.contains(hit.drawing.id) {
                    outline(hit.drawing.annotationBounds, on: page, color: .systemRed, in: context)
                }
            }
            if let marquee = gesture.marquee { outline(marquee, on: page, color: .systemTeal, in: context) }
            context.restoreGState()
        }
        if gesture == nil, let pending = pendingLine, pending.points.count > 1 {
            drawPreview(PDFDrawing(kind: .line, style: session.style(for: .line), points: pending.points),
                        on: pending.page, in: context)
        }
        if session.textEdit == nil, let page = session.selectedPage, pdfView.visiblePages.contains(page) {
            let preview = gesture?.page === page ? gesture?.preview ?? [] : []
            let drawings = preview.isEmpty ? session.selection : preview
            for drawing in drawings { outline(drawing.bounds, on: page, color: .systemTeal, in: context) }
            if drawings.count == 1, let drawing = drawings.first, session.textEdit == nil {
                for point in handlePoints(for: drawing) {
                    let box = handleRect(at: viewPoint(point, on: page), size: 7)
                    context.setFillColor(NSColor.white.cgColor)
                    context.fill(box)
                    context.setStrokeColor(NSColor.systemTeal.cgColor)
                    context.stroke(box, width: 1.5)
                }
            }
        }
    }

    private func outline(_ bounds: CGRect, on page: PDFPage, color: NSColor, in context: CGContext) {
        guard let pdfView else { return }
        let rect = pdfView.convert(bounds, from: page).insetBy(dx: -2, dy: -2)
        context.setStrokeColor(color.cgColor)
        context.stroke(rect, width: 1.5)
    }

    private func drawPreview(_ drawing: PDFDrawing, on page: PDFPage, in context: CGContext) {
        context.saveGState()
        context.concatenate(pageTransform(for: page))
        drawing.drawAppearance(in: context)
        context.restoreGState()
    }

    private func pageTransform(for page: PDFPage) -> CGAffineTransform {
        let origin = viewPoint(.zero, on: page)
        let x = viewPoint(CGPoint(x: 1, y: 0), on: page)
        let y = viewPoint(CGPoint(x: 0, y: 1), on: page)
        return CGAffineTransform(a: x.x - origin.x, b: x.y - origin.y,
                                 c: y.x - origin.x, d: y.y - origin.y, tx: origin.x, ty: origin.y)
    }
}
