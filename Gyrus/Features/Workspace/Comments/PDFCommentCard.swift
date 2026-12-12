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
    case regions([(PDFPage, CGRect)])
    case text(PDFSelection)
    case point(PDFPage, CGRect)
    case drawing(PDFPage, UUID)

    var regions: [PDFCommentAnchor.Region] {
        switch self {
        case .regions(let targets):
            targets.map { PDFCommentAnchor.Region(page: $0.0, bounds: $0.1) }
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
    let delete: () -> Void
    let saveStatus: String
    let canEdit: Bool
    let updateNote: (String) -> Void
    let onFrameChange: (CGRect) -> Void

    @Binding var draft: String
    @AppStorage("pdfCommentWidth") private var commentWidth = 280.0
    @AppStorage("pdfCommentHeight") private var commentHeight = 280.0
    @AppStorage("pdfCommentOriginX") private var commentOriginX: Double?
    @AppStorage("pdfCommentOriginY") private var commentOriginY: Double?
    @GestureState private var move = CGSize.zero
    @GestureState private var resizedFrame: CGRect?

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
                switch comment.content {
                case .draft:
                    CommentMarkdownText(mode: .draft($draft))
                case .note(let annotation):
                    if canEdit {
                        CommentMarkdownText(mode: .draft(Binding(get: { draft }, set: { text in
                            draft = text
                            updateNote(text)
                        })))
                    } else {
                        CommentMarkdownText(mode: .note(PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? ""))
                    }
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 22)

            HStack {
                Text(saveStatus).font(.caption).foregroundStyle(.secondary)
                Spacer()
                switch comment.content {
                case .draft(let selection):
                    Button("Cancel", role: .cancel, action: close)
                    Button("Comment") { submit(draft, selection) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                case .note:
                    Button("Delete Comment", role: .destructive, action: delete)
                        .disabled(!canEdit)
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
                resizeHandle(at: .topLeading, cursor: .topLeading, frame: restingFrame)
            }
            .overlay(alignment: .topTrailing) {
                resizeHandle(at: .topTrailing, cursor: .topTrailing, frame: restingFrame)
            }
            .overlay(alignment: .bottomLeading) {
                resizeHandle(at: .bottomLeading, cursor: .bottomLeading, frame: restingFrame)
            }
            .overlay(alignment: .bottomTrailing) {
                resizeHandle(at: .bottomTrailing, cursor: .bottomTrailing, frame: restingFrame)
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
    }

    private var header: some View {
        HStack(spacing: 4) {
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(commentText, forType: .string)
            } label: {
                Image(systemName: "square.on.square")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CommentIconButtonStyle())
            .disabled(commentText.isEmpty)
            .help("Copy comment")
            .accessibilityLabel("Copy comment")

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CommentIconButtonStyle(isClose: true))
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

    private func resizeHandle(at alignment: Alignment, cursor: FrameResizePosition, frame: CGRect) -> some View {
        Color.clear
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: cursor))
            .gesture(DragGesture(coordinateSpace: .global)
                .updating($resizedFrame) { value, state, _ in
                    state = resize(frame, at: alignment, by: value.translation)
                }
                .onEnded { value in
                    let resized = resize(frame, at: alignment, by: value.translation)
                    saveSize(width: resized.width, height: resized.height)
                    nudge(from: resized.origin, size: resized.size)
                })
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

private struct CommentIconButtonStyle: ButtonStyle {
    var isClose = false

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let isHighlighted = isEnabled && (isHovered || configuration.isPressed)
        configuration.label
            .foregroundStyle(isClose ? Color(red: 0.39, green: 0.07, blue: 0.07) : .primary)
            .background {
                if isClose {
                    Circle()
                        .fill(isHighlighted ? Color(red: 1, green: 0.48, blue: 0.45) :
                                                Color(red: 1, green: 0.36, blue: 0.33))
                        .frame(width: 16, height: 16)
                } else {
                    Circle()
                        .fill(.primary.opacity(isHighlighted ? 0.16 : 0))
                }
            }
            .opacity(isEnabled ? 1 : 0.5)
            .onHover { isHovered = $0 }
    }
}
