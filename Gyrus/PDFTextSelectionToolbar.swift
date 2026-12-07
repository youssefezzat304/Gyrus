import AppKit
import PDFKit
import SwiftUI

struct PDFTextSelectionToolbar: View {
    let copy: (() -> Void)?
    let searchSelection: (() -> Void)?
    let canAnnotate: Bool
    @Binding var styles: [PDFTextMarkup: PDFMarkupStyle]
    let applyMarkup: (PDFTextMarkup, PDFMarkupStyle, Bool) -> Void
    let comment: () -> Void
    let erase: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inspectedMarkup: PDFTextMarkup = .highlight
    @State private var showsOptions = false
    private let shape = RoundedRectangle(cornerRadius: 12)

    var body: some View {
        MarkupToolbarLayout(inspectedMarkup: inspectedMarkup, progress: showsOptions ? 1 : 0) {
            ReaderButton("Back to text actions", symbol: "chevron.left", action: closeOptions)
                .layoutValue(key: MarkupToolbarPosition.self, value: .back)
                .accessibilitySortPriority(2)
                .presentInToolbar(showsOptions)
            action("Copy", symbol: "doc.on.doc", perform: copy)
                .presentInToolbar(!showsOptions)
            ReaderButton("Search for Selected Text", symbol: "magnifyingglass", action: searchSelection)
                .help("Search for selected text in this PDF")
                .presentInToolbar(!showsOptions)
            separator
                .presentInToolbar(!showsOptions)
            ForEach(PDFTextMarkup.allCases, id: \.self) { markup in
                if markup != .highlight {
                    separator
                        .presentInToolbar(!showsOptions)
                }
                action(markup.rawValue, perform: canAnnotate ? {
                    applyMarkup(markup, style(for: markup), true)
                } : nil)
                .layoutValue(key: MarkupToolbarPosition.self, value: .title(markup))
                .accessibilitySortPriority(showsOptions ? 1 : 0)
                .presentInToolbar(!showsOptions || inspectedMarkup == markup)

                MarkupOptionsButton(markup: markup, style: style(for: markup), isDark: colorScheme == .dark) {
                    inspectedMarkup = markup
                    setOptionsVisible(true)
                }
                .disabled(!canAnnotate)
                .presentInToolbar(!showsOptions)
            }
            separator
                .presentInToolbar(!showsOptions)
            action("Comment", symbol: "bubble.left", perform: canAnnotate ? comment : nil)
                .presentInToolbar(!showsOptions)
            ReaderButton("Erase Markup", symbol: "eraser", action: erase)
                .help("Erase highlights, underlines, and strikethroughs touching the selection")
                .presentInToolbar(!showsOptions)
            palette
                .layoutValue(key: MarkupToolbarPosition.self, value: .palette)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(hasStrokeOptions ? "Colors and stroke widths" : "Colors")
                .presentInToolbar(showsOptions)
        }
        .padding(5)
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.9), in: shape)
        .background(.regularMaterial, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.primary.opacity(0.14))
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selected text actions")
        .onExitCommand {
            if showsOptions { closeOptions() }
        }
        .scaleEffect(1.2, anchor: .bottom)
    }

    private var palette: some View {
        let current = style(for: inspectedMarkup)
        let dark = colorScheme == .dark
        return HStack(spacing: 3) {
            separator
            ForEach(PDFMarkupColor.allCases, id: \.self) { color in
                let selected = current.color == color
                Button {
                    changeStyle(PDFMarkupStyle(color: color, stroke: current.stroke))
                } label: {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: color.swatchColor(dark: dark)))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(.primary.opacity(0.16))
                        }
                        .overlay {
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(dark ? .white : .black.opacity(0.8))
                            }
                        }
                        .frame(width: 19, height: 19)
                        .frame(minWidth: 23, maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(ReaderButtonStyle(isSelected: false))
                .accessibilityLabel(color.rawValue.capitalized)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(color.rawValue.capitalized)
            }
            if hasStrokeOptions {
                separator
                ForEach(PDFMarkupStroke.allCases, id: \.self) { stroke in
                    let selected = stroke == current.stroke
                    Button {
                        changeStyle(PDFMarkupStyle(color: current.color, stroke: stroke))
                    } label: {
                        Capsule()
                            .fill(.primary)
                            .frame(width: 14, height: stroke.width)
                            .frame(width: 25, height: 34)
                    }
                    .buttonStyle(ReaderButtonStyle(isSelected: selected))
                    .accessibilityLabel("\(stroke.rawValue) Stroke")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help("\(stroke.rawValue) Stroke")
                }
            }
        }
    }

    private var hasStrokeOptions: Bool { inspectedMarkup != .highlight }

    private var separator: some View {
        Rectangle()
            .fill(.primary.opacity(0.12))
            .frame(width: 1, height: 20)
            .accessibilityHidden(true)
    }

    private func action(_ title: String, symbol: String? = nil, perform: (() -> Void)?) -> some View {
        Button {
            perform?()
        } label: {
            Group {
                if let symbol {
                    Label(title, systemImage: symbol)
                } else {
                    Text(title)
                }
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 6)
            .frame(minHeight: 34)
        }
        .buttonStyle(ReaderButtonStyle(isSelected: false))
        .foregroundStyle(perform == nil ? .secondary : .primary)
        .disabled(perform == nil)
    }

    private func style(for markup: PDFTextMarkup) -> PDFMarkupStyle {
        styles[markup] ?? markup.defaultStyle
    }

    private func changeStyle(_ style: PDFMarkupStyle) {
        styles[inspectedMarkup] = style
        applyMarkup(inspectedMarkup, style, false)
    }

    private func closeOptions() {
        setOptionsVisible(false)
    }

    private func setOptionsVisible(_ visible: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.26)) {
            showsOptions = visible
        }
    }
}

private struct MarkupOptionsButton: View {
    let markup: PDFTextMarkup
    let style: PDFMarkupStyle
    let isDark: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            let fill = Color(nsColor: style.color.swatchColor(dark: isDark))
            RoundedRectangle(cornerRadius: 4)
                .fill(markup == .highlight ? fill : .primary.opacity(0.06))
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.primary.opacity(0.18))
                }
                .overlay {
                    if markup != .highlight {
                        Capsule()
                            .fill(fill)
                            .frame(width: 10, height: style.stroke.width)
                    }
                }
                .frame(width: 19, height: 19)
                .frame(width: 25, height: 34)
        }
        .buttonStyle(ReaderButtonStyle(isSelected: false))
        .accessibilityLabel("\(markup.rawValue) Options")
        .help("\(markup.rawValue) Options")
    }
}

private nonisolated enum MarkupToolbarPosition: LayoutValueKey, Equatable {
    case action
    case title(PDFTextMarkup)
    case back
    case palette

    static let defaultValue = Self.action
}

private struct MarkupToolbarLayout: Layout {
    let inspectedMarkup: PDFTextMarkup
    var progress: CGFloat
    private let spacing: CGFloat = 3

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let actions = subviews.filter {
            $0[MarkupToolbarPosition.self] != .back && $0[MarkupToolbarPosition.self] != .palette
        }
        let width = actions.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(.unspecified).width }
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: width + CGFloat(max(0, actions.count - 1)) * spacing, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let titleIndex = subviews.firstIndex(where: { $0[MarkupToolbarPosition.self] == .title(inspectedMarkup) })
        else { return }
        let backWidth = subviews.first { $0[MarkupToolbarPosition.self] == .back }?.sizeThatFits(.unspecified).width ?? 0
        let titleX = backWidth + spacing
        let paletteX = titleX + subviews[titleIndex].sizeThatFits(.unspecified).width + spacing
        var actionX: CGFloat = 0
        for index in subviews.indices {
            let view = subviews[index]
            let size = view.sizeThatFits(.unspecified)
            var itemProposal = ProposedViewSize(size)
            let start: CGFloat
            let end: CGFloat
            switch view[MarkupToolbarPosition.self] {
            case .back:
                start = -size.width - spacing
                end = 0
            case .palette:
                start = bounds.width + spacing
                end = paletteX
                itemProposal.width = max(0, bounds.width - paletteX)
            case .action, .title:
                start = actionX
                if index == titleIndex {
                    end = titleX
                } else {
                    end = start + (index < titleIndex ? -bounds.width : bounds.width)
                }
                actionX += size.width + spacing
            }
            let x = start + (end - start) * progress
            view.place(at: CGPoint(x: bounds.minX + x, y: bounds.midY),
                       anchor: .leading, proposal: itemProposal)
        }
    }
}

private extension View {
    func presentInToolbar(_ present: Bool) -> some View {
        allowsHitTesting(present)
            .accessibilityHidden(!present)
            .disabled(!present)
    }
}

struct PDFComment: Identifiable {
    enum Content {
        case draft(PDFSelection)
        case note(String)
    }

    let id = UUID()
    let content: Content
}

struct PDFCommentSheet: View {
    let comment: PDFComment
    let addComment: (String, PDFSelection) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditorFocused: Bool
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch comment.content {
            case .draft(let selection):
                Text("Add Comment")
                    .font(.headline)
                if let quote = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
                    Text(quote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                TextEditor(text: $draft)
                    .font(.body)
                    .frame(height: 112)
                    .border(.quaternary)
                    .accessibilityLabel("Comment text")
                    .focused($isEditorFocused)
                    .defaultFocus($isEditorFocused, true)
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Add Comment") {
                        addComment(draft, selection)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .note(let contents):
                Text("Comment")
                    .font(.headline)
                ScrollView {
                    Text(contents)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(idealHeight: 112, maxHeight: 200)
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 380)
    }
}
