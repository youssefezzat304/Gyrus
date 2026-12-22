import AppKit
import PDFKit
import SwiftUI

struct PDFCommentAnchor {
    struct Region {
        let page: PDFPage
        let bounds: CGRect
    }

    let id = UUID()
    let regions: [Region]
}

enum PDFCommentDraftTarget {
    case text(PDFSelection)
    case point(PDFPage, CGRect)
    case drawing(PDFPage, UUID)

    var regions: [PDFCommentAnchor.Region] {
        switch self {
        case .text(let selection):
            selection.pages.map { PDFCommentAnchor.Region(page: $0, bounds: selection.bounds(for: $0)) }
        case .point(let page, let bounds):
            [PDFCommentAnchor.Region(page: page, bounds: bounds)]
        case .drawing(let page, let id):
            page.annotations.compactMap { annotation in
                guard PDFDrawing.read(annotation)?.id == id else { return nil }
                return PDFCommentAnchor.Region(page: page, bounds: annotation.bounds)
            }
        }
    }
}

struct PDFComment: Identifiable {
    enum Content {
        case draft(PDFCommentDraftTarget)
        case note(PDFAnnotation)
    }

    let anchor: PDFCommentAnchor
    let content: Content

    var id: UUID { anchor.id }

    static func draft(_ target: PDFCommentDraftTarget) -> Self {
        Self(anchor: PDFCommentAnchor(regions: target.regions), content: .draft(target))
    }

    static func note(_ annotation: PDFAnnotation, page: PDFPage, bounds: CGRect) -> Self {
        let anchor = PDFCommentAnchor(regions: [PDFCommentAnchor.Region(page: page, bounds: bounds)])
        return Self(anchor: anchor, content: .note(annotation))
    }
}

struct PDFCommentCard: View {
    let comment: PDFComment
    let anchor: CGRect
    let viewport: CGSize
    let submit: (String, PDFCommentDraftTarget) -> Void
    let close: () -> Void
    let canEdit: Bool
    let writingFile: Bool
    let saveStatus: String
    let deleteNote: (PDFAnnotation) -> Void
    let onFrameChange: (CGRect) -> Void

    let reference: MarkdownReference?
    @Binding var draft: String
    @AppStorage("pdfCommentWidth") private var commentWidth = 280.0
    @AppStorage("pdfCommentHeight") private var commentHeight = 280.0
    @AppStorage("pdfCommentOriginX") private var commentOriginX: Double?
    @AppStorage("pdfCommentOriginY") private var commentOriginY: Double?
    @GestureState private var move = CGSize.zero
    @State private var resizedFrame: CGRect?
    @State private var showDeleteConfirmation = false
    @State private var markdownEditor = MarkdownEditorController()

    @State private var beganEditing = false
    private var reading: Bool {
        if case .note = comment.content, !canEdit || !beganEditing { return true }
        return markdownEditor.mode == .reading
    }

    private var markdownConfiguration: MarkdownConfiguration {
        MarkdownConfiguration(accessibilityLabel: "Comment text", autofocus: true, reference: reference)
    }
    private let margin: CGFloat = 12

    var body: some View {
        let restingSize = fittedSize(width: commentWidth, height: commentHeight)
        let origin = constrained(savedOrigin ?? anchoredOrigin(for: restingSize), size: restingSize)
        let restingFrame = CGRect(origin: origin, size: restingSize)
        let frame = resizedFrame ?? restingFrame
        let size = frame.size
        let position = constrained(CGPoint(x: frame.minX + move.width, y: frame.minY + move.height), size: size)
        let moveGesture = DragGesture(coordinateSpace: .global)
            .updating($move) { value, state, _ in state = value.translation }
            .onEnded { value in
                nudge(from: origin, size: size, dx: value.translation.width, dy: value.translation.height)
            }

        let content = VStack(spacing: 8) {
            header
            .background { dragSurface(moveGesture) }

            Group {
                if reading {
                    MarkdownView(content: commentText, configuration: markdownConfiguration)
                } else {
                    MarkdownEditor(text: $draft, controller: markdownEditor, configuration: markdownConfiguration)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 22)

            HStack(spacing: 5) {
                if case .note = comment.content, beganEditing || writingFile {
                    Text(saveStatus)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .help(saveStatus == "Empty" ? "Closing keeps the last saved text. Use Delete to remove this comment." : saveStatus)
                }
                Spacer(minLength: 0)
                switch comment.content {
                case .draft(let selection):
                    Button("Cancel", role: .cancel, action: close)
                    Button("Comment") { submit(draft, selection) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                case .note:
                    if canEdit {
                        Button("Delete", role: .destructive) { showDeleteConfirmation = true }
                            .disabled(writingFile)
                    }
                    Button("Close", action: close)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 22)
            .padding(.bottom, 12)
            .background { dragSurface(moveGesture) }
        }
        let panel = content
            .frame(width: size.width, height: size.height)
            .background { WorkspaceSurface(kind: .floating, radius: 12) }
            .overlay(alignment: .topLeading) {
                resizeHandle(at: .topLeading, cursor: .topLeft, frame: restingFrame)
            }
            .overlay(alignment: .topTrailing) {
                resizeHandle(at: .topTrailing, cursor: .topRight, frame: restingFrame)
            }
            .overlay(alignment: .bottomLeading) {
                resizeHandle(at: .bottomLeading, cursor: .bottomLeft, frame: restingFrame)
            }
            .overlay(alignment: .bottomTrailing) {
                resizeHandle(at: .bottomTrailing, cursor: .bottomRight, frame: restingFrame)
            }

        return panel
            .accessibilityElement(children: .contain)
            .accessibilityLabel("PDF comment")
            .accessibilityAction(named: Text("Move Left")) { nudge(from: position, size: size, dx: -24) }
            .accessibilityAction(named: Text("Move Right")) { nudge(from: position, size: size, dx: 24) }
            .accessibilityAction(named: Text("Move Up")) { nudge(from: position, size: size, dy: -24) }
            .accessibilityAction(named: Text("Move Down")) { nudge(from: position, size: size, dy: 24) }
            .accessibilityAction(named: Text("Enlarge Comment")) {
                saveSize(width: size.width + 24, height: size.height + 24)
            }
            .accessibilityAction(named: Text("Shrink Comment")) {
                saveSize(width: size.width - 24, height: size.height - 24)
            }
            .position(x: position.x + size.width / 2, y: position.y + size.height / 2)
            .onChange(of: CGRect(origin: position, size: size), initial: true) { _, frame in
                onFrameChange(frame)
            }
            .alert("Delete comment?", isPresented: $showDeleteConfirmation) {
                Button("Delete", role: .destructive) {
                    if case .note(let annotation) = comment.content { deleteNote(annotation) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The comment and any unsubmitted changes to it will be removed. You can restore the deleted comment using History.")
            }
    }

    private var header: some View {
        HStack(spacing: 4) {
            if canEdit {
                if reading {
                    Button {
                        beganEditing = true
                        markdownEditor.mode = .live
                    } label: { Label("Edit", systemImage: "pencil") }
                    .buttonStyle(.borderless)
                } else {
                    MarkdownToolbar(controller: markdownEditor, reference: reference)
                }
            }
            Spacer(minLength: 0)
            Divider().frame(height: 16)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(commentText, forType: .string)
            } label: {
                Image(systemName: "square.on.square")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(FloatingIconButtonStyle())
            .disabled(commentText.isEmpty)
            .help("Copy comment")
            .accessibilityLabel("Copy comment")

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(FloatingIconButtonStyle(isClose: true))
            .keyboardShortcut(.cancelAction)
            .help("Close comment")
            .accessibilityLabel("Close comment")
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.leading, 12)
        .padding(.trailing, 22)
        .padding(.top, 10)
    }

    private func dragSurface(_ gesture: some Gesture) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(gesture)
            .pointerStyle(move == .zero ? .grabIdle : .grabActive)
            .accessibilityHidden(true)
    }

    private func resizeHandle(at alignment: Alignment, cursor: NSCursor.FrameResizePosition, frame: CGRect) -> some View {
        CommentResizeHandle(position: cursor, onDrag: { translation in
            resizedFrame = resize(frame, at: alignment, by: translation)
        }, onEnd: { translation in
            let resized = resize(frame, at: alignment, by: translation)
            saveSize(width: resized.width, height: resized.height)
            nudge(from: resized.origin, size: resized.size)
            resizedFrame = nil
        })
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
    }

    private func resize(_ frame: CGRect, at alignment: Alignment, by translation: CGSize) -> CGRect {
        let movesLeft = alignment.horizontal == .leading
        let movesTop = alignment.vertical == .top
        let maxWidth = movesLeft ? frame.maxX - margin : viewport.width - margin - frame.minX
        let maxHeight = movesTop ? frame.maxY - margin : viewport.height - margin - frame.minY
        let width = min(max(frame.width + (movesLeft ? -translation.width : translation.width),
                            min(frame.width, 210)), max(frame.width, maxWidth))
        let height = min(max(frame.height + (movesTop ? -translation.height : translation.height),
                             min(frame.height, 130)), max(frame.height, maxHeight))
        return CGRect(x: movesLeft ? frame.maxX - width : frame.minX,
                      y: movesTop ? frame.maxY - height : frame.minY, width: width, height: height)
    }

    private var commentText: String {
        if case .note(let annotation) = comment.content, !canEdit {
            return PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? ""
        }
        return draft
    }

    private var savedOrigin: CGPoint? {
        guard let commentOriginX, let commentOriginY else { return nil }
        return CGPoint(x: commentOriginX, y: commentOriginY)
    }

    private func saveSize(width: CGFloat, height: CGFloat) {
        let size = fittedSize(width: width, height: height)
        commentWidth = size.width
        commentHeight = size.height
    }

    private func anchoredOrigin(for size: CGSize) -> CGPoint {
        let below = viewport.height - anchor.maxY - margin
        let above = anchor.minY - margin
        let gap: CGFloat = 10
        let placeBelow = below >= size.height + gap || below >= above
        let y = placeBelow ? anchor.maxY + gap : anchor.minY - size.height - gap
        return CGPoint(x: anchor.midX - size.width / 2, y: y)
    }

    private func fittedSize(width: CGFloat, height: CGFloat) -> CGSize {
        CGSize(width: min(max(width, 210), max(1, viewport.width - 2 * margin)),
               height: min(max(height, 130), max(1, viewport.height - 2 * margin)))
    }

    private func constrained(_ origin: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x: min(max(origin.x, margin), max(margin, viewport.width - margin - size.width)),
                y: min(max(origin.y, margin), max(margin, viewport.height - margin - size.height)))
    }

    private func nudge(from origin: CGPoint, size: CGSize, dx: CGFloat = 0, dy: CGFloat = 0) {
        let position = constrained(CGPoint(x: origin.x + dx, y: origin.y + dy), size: size)
        commentOriginX = position.x
        commentOriginY = position.y
    }
}

/// Native cursor rectangles take precedence over the NSTextView's cursor at a card corner.
private struct CommentResizeHandle: NSViewRepresentable {
    let position: NSCursor.FrameResizePosition
    let onDrag: (CGSize) -> Void
    let onEnd: (CGSize) -> Void

    func makeNSView(context: Context) -> Grip { Grip() }

    func updateNSView(_ view: Grip, context: Context) {
        view.cursor = .frameResize(position: position, directions: .all)
        view.onDrag = onDrag
        view.onEnd = onEnd
    }

    final class Grip: NSView {
        var cursor = NSCursor.arrow
        var onDrag: ((CGSize) -> Void)?
        var onEnd: ((CGSize) -> Void)?
        private var start: NSPoint?
        private var dragAction: ((CGSize) -> Void)?
        private var endAction: ((CGSize) -> Void)?
        private var cursorTracking: NSTrackingArea?

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: cursor)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let cursorTracking { removeTrackingArea(cursorTracking) }
            let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)
            cursorTracking = area
            addTrackingArea(area)
        }

        override func cursorUpdate(with event: NSEvent) { cursor.set() }

        override func mouseDown(with event: NSEvent) {
            start = event.locationInWindow
            dragAction = onDrag
            endAction = onEnd
            cursor.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            cursor.set()
            dragAction?(translation(from: start, to: event.locationInWindow))
        }

        override func mouseUp(with event: NSEvent) {
            guard let start else { return }
            endAction?(translation(from: start, to: event.locationInWindow))
            self.start = nil
            dragAction = nil
            endAction = nil
            window?.invalidateCursorRects(for: self)
        }

        private func translation(from start: NSPoint, to end: NSPoint) -> CGSize {
            CGSize(width: end.x - start.x, height: start.y - end.y)
        }
    }
}
