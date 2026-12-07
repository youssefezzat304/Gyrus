import SwiftUI

struct PDFDrawingToolbar: View {
    let session: PDFDrawingSession
    let duplicate: () -> Void
    let delete: () -> Void
    let addComment: () -> Void
    let isDisabled: Bool
    var body: some View {
        HStack(spacing: 2) {
            ForEach(PDFDrawingTool.allCases, id: \.self) { tool in
                if [.pen, .line, .text, .eraser].contains(tool) {
                    separator
                }
                ReaderButton(tool.title, symbol: tool.symbol, isSelected: session.tool == tool,
                             selectionColor: Color(nsColor: .systemTeal)) {
                    session.choose(tool)
                }
                .help(tool == .line ? "Line (L) · Drag a segment, or click vertices and press Return" :
                      "\(tool.title) (\(tool.key.uppercased()))")
            }
            separator
            Menu {
                Toggle("Keep Tool Active", isOn: Binding(get: { session.keepTool }, set: { session.keepTool = $0 }))
                if !session.selection.isEmpty {
                    Divider()
                    Button("Duplicate", action: duplicate)
                    Button("Delete", role: .destructive, action: delete)
                    if session.selection.count == 1 { Button("Comment on Annotation", action: addComment) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 30, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("Annotation Actions")
            .help("Annotation Actions")
        }
        .disabled(isDisabled)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Annotation tools")
    }

    private var separator: some View {
        Divider().frame(height: 20).padding(.horizontal, 2)
    }

}

struct PDFDrawingTextEditor: View {
    let edit: PDFDrawingSession.TextEdit
    let frame: CGRect
    let viewport: CGSize
    let cancel: () -> Void
    let save: (String) -> Void
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        let width = min(max(frame.width, 185), max(1, viewport.width - 16))
        let height = min(max(frame.height, 90), max(1, viewport.height - 16))
        VStack(spacing: 4) {
            TextEditor(text: $text)
                .font(Font(edit.drawing.style.font))
                .scrollContentBackground(.hidden)
                .focused($focused)
                .accessibilityLabel("Annotation text")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(edit.isNew ? "Add Text" : "Done") { save(text) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(6)
        .frame(width: width, height: height)
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .systemTeal)) }
        .position(x: min(max(frame.minX, 8), max(8, viewport.width - width - 8)) + width / 2,
                  y: min(max(frame.minY, 8), max(8, viewport.height - height - 8)) + height / 2)
        .onAppear { focused = true }
    }
}
