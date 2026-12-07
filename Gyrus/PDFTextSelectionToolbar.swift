import AppKit
import PDFKit
import SwiftUI

enum PDFTextMarkup: String, CaseIterable {
    case highlight = "Highlight"
    case underline = "Underline"
    case strikethrough = "Strikethrough"

    var subtype: PDFAnnotationSubtype {
        switch self {
        case .highlight: .highlight
        case .underline: .underline
        case .strikethrough: .strikeOut
        }
    }

    var color: NSColor {
        switch self {
        case .highlight: .systemYellow.withAlphaComponent(0.55)
        case .underline: .systemBlue
        case .strikethrough: .systemRed
        }
    }

    var symbol: String {
        switch self {
        case .highlight: "highlighter"
        case .underline: "underline"
        case .strikethrough: "strikethrough"
        }
    }
}

struct PDFTextSelectionToolbar: View {
    let copy: (() -> Void)?
    let canAnnotate: Bool
    let applyMarkup: (PDFTextMarkup) -> Void
    let comment: () -> Void

    private let shape = RoundedRectangle(cornerRadius: 12)

    var body: some View {
        HStack(spacing: 3) {
            action("Copy", symbol: "doc.on.doc", perform: copy)
            separator
            ForEach(PDFTextMarkup.allCases, id: \.self) { markup in
                action(markup.rawValue, symbol: markup.symbol,
                       perform: canAnnotate ? { applyMarkup(markup) } : nil)
            }
            separator
            action("Comment", symbol: "bubble.left", perform: canAnnotate ? comment : nil)
        }
        .padding(5)
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.9), in: shape)
        .background(.regularMaterial, in: shape)
        .overlay {
            shape.strokeBorder(.primary.opacity(0.14))
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selected text actions")
    }

    private var separator: some View {
        Rectangle()
            .fill(.primary.opacity(0.12))
            .frame(width: 1, height: 20)
            .accessibilityHidden(true)
    }

    private func action(_ title: String, symbol: String, perform: (() -> Void)?) -> some View {
        Button {
            perform?()
        } label: {
            Label(title, systemImage: symbol)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 8)
                .frame(minHeight: 34)
        }
        .buttonStyle(ReaderButtonStyle(isSelected: false))
        .foregroundStyle(perform == nil ? .secondary : .primary)
        .disabled(perform == nil)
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
