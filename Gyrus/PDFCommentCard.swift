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

struct PDFComment: Identifiable {
    enum Content {
        case draft(PDFSelection)
        case note(PDFAnnotation)
    }

    let anchor: PDFCommentAnchor
    let content: Content

    var id: UUID { anchor.id }

    static func draft(_ selection: PDFSelection) -> Self {
        let regions = selection.pages.map { PDFCommentAnchor.Region(page: $0, bounds: selection.bounds(for: $0)) }
        return Self(anchor: PDFCommentAnchor(regions: regions), content: .draft(selection))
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
    let submit: (String, PDFSelection) -> Void
    let close: () -> Void
    let canEdit: Bool
    let updateNote: (String) -> Void

    @Binding var draft: String
    @AppStorage("pdfCommentWidth") private var commentWidth = 280.0
    @AppStorage("pdfCommentHeight") private var commentHeight = 280.0
    @AppStorage("pdfCommentOriginX") private var commentOriginX: Double?
    @AppStorage("pdfCommentOriginY") private var commentOriginY: Double?
    @State private var resizeOrigin: CGPoint?
    @GestureState private var move = CGSize.zero
    @GestureState private var resize = CGSize.zero

    private let margin: CGFloat = 12

    var body: some View {
        let restingSize = fittedSize(width: commentWidth, height: commentHeight)
        let size = fittedSize(width: restingSize.width + resize.width, height: restingSize.height + resize.height)
        let origin = constrained(resizeOrigin ?? savedOrigin ?? anchoredOrigin(for: size), size: size)
        let position = constrained(CGPoint(x: origin.x + move.width, y: origin.y + move.height), size: size)
        let moveGesture = DragGesture(coordinateSpace: .global)
            .updating($move) { value, state, _ in state = value.translation }
            .onEnded { value in
                nudge(from: origin, size: size, dx: value.translation.width, dy: value.translation.height)
            }

        VStack(spacing: 8) {
            HStack(spacing: 4) {
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commentText, forType: .string)
                } label: {
                    Image(systemName: "document.on.document")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(commentText.isEmpty)
                .help("Copy comment")
                .accessibilityLabel("Copy comment")

                Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .gesture(moveGesture)
                    .help("Drag to move the comment")
                    .accessibilityHidden(true)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.leading, 12)
            .padding(.trailing, 22)
            .padding(.top, 10)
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
                Spacer()
                switch comment.content {
                case .draft(let selection):
                    Button("Cancel", role: .cancel, action: close)
                        .keyboardShortcut(.cancelAction)
                    Button("Comment") { submit(draft, selection) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                case .note:
                    Button("Close", action: close)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 22)
            .padding(.bottom, 12)
            .background { dragSurface(moveGesture) }
        }
        .frame(width: size.width, height: size.height)
        .glassEffect(.regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.35)),
                     in: RoundedRectangle(cornerRadius: 18))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "arrow.down.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
                .gesture(DragGesture(coordinateSpace: .global)
                    .updating($resize) { value, state, _ in state = value.translation }
                    .onChanged { _ in
                        if resizeOrigin == nil {
                            resizeOrigin = constrained(savedOrigin ?? anchoredOrigin(for: restingSize), size: restingSize)
                        }
                    }
                    .onEnded { value in
                        saveSize(width: restingSize.width + value.translation.width,
                                 height: restingSize.height + value.translation.height)
                        nudge(from: resizeOrigin ?? origin, size: fittedSize(width: commentWidth, height: commentHeight))
                        resizeOrigin = nil
                    })
                .help("Drag to resize the comment")
                .accessibilityHidden(true)
        }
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
    }

    private func dragSurface(_ gesture: some Gesture) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(gesture)
            .accessibilityHidden(true)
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
