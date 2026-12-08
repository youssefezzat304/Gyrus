import PDFKit
import SwiftUI

struct CommentMarker: Identifiable, Equatable {
    let id: String
    let number: Int
    let pageNumber: Int
    let page: PDFPage
    let annotation: PDFAnnotation
    let bounds: CGRect
    let textBounds: [CGRect]
    let text: String

    static func index(_ document: PDFDocument) -> [Self] {
        var numbers: [String: Int] = [:]
        return (0..<document.pageCount).flatMap { pageIndex -> [Self] in
            guard let page = document.page(at: pageIndex) else { return [] }
            return page.annotations.enumerated().compactMap { index, annotation in
                let legacy = annotation.type == "Text"
                guard let text = PDFMarkup.commentText(in: annotation) ?? (legacy ? annotation.contents : nil),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let id = "\(pageIndex):\(index)"
                let name = annotation.value(forAnnotationKey: .name) as? String
                let group = name.flatMap { $0.hasPrefix("gyrus-comment/") ? $0 : nil } ?? id
                let number = numbers[group] ?? numbers.count + 1
                numbers[group] = number
                let regions = legacy ? [annotation.bounds] : PDFMarkup.quadRegions(of: annotation)
                let bounds = regions.reduce(CGRect.null) { $0.union($1) }
                guard !bounds.isEmpty else { return nil }
                return Self(id: id, number: number, pageNumber: pageIndex + 1, page: page, annotation: annotation, bounds: bounds, textBounds: regions, text: text)
            }
        }
    }
}

struct CommentsSidebar: View {
    let comments: [CommentMarker]
    let selected: CommentMarker?
    let open: (CommentMarker) -> Void
    @Environment(\.colorScheme) private var colorScheme
    private var accent: Color { WorkspaceColors(dark: colorScheme == .dark).accent }
    private let cardShape = RoundedRectangle(cornerRadius: 9)

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if comments.isEmpty {
                    Text("No comments")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
                ForEach(comments) { marker in
                    let isSelected = selected?.annotation === marker.annotation
                    Button { open(marker) } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(marker.number, format: .number)
                                    .font(.caption.weight(.semibold))
                                    .monospacedDigit()
                                    .padding(.horizontal, 6)
                                    .frame(minWidth: 24, minHeight: 24)
                                    .background(accent.opacity(0.16), in: Capsule())
                                Text("On page \(marker.pageNumber)")
                                    .font(.callout.weight(.semibold))
                            }
                            Text(marker.text.trimmingCharacters(in: .whitespacesAndNewlines))
                                .font(.callout)
                                .lineLimit(3)
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    }
                    .buttonStyle(ReaderButtonStyle(isSelected: false))
                    .background(isSelected ? accent.opacity(0.10) : .primary.opacity(0.035),
                                in: cardShape)
                    .clipShape(cardShape)
                    .overlay {
                        cardShape.strokeBorder(isSelected ? accent.opacity(0.35) : .primary.opacity(0.12))
                            .allowsHitTesting(false)
                    }
                    .accessibilityLabel("Comment \(marker.number). On page \(marker.pageNumber). \(marker.text)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("Comments")
    }
}
