import SwiftUI

struct PDFDrawingToolbar: View {
    let session: PDFDrawingSession
    let changeStyle: (PDFDrawing.Style, PDFDrawing.Kind) -> Void
    let duplicate: () -> Void
    let delete: () -> Void
    let addComment: () -> Void
    let isDisabled: Bool
    @State private var showsStyle = false

    private var styleKind: PDFDrawing.Kind? {
        session.selection.first?.kind ?? session.tool.kind
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(PDFDrawingTool.allCases, id: \.self) { tool in
                if [.pen, .line, .text, .eraser].contains(tool) {
                    separator
                }
                ReaderButton(tool.title, symbol: tool.symbol, isSelected: session.tool == tool,
                             selectionColor: Color(nsColor: .systemTeal)) {
                    showsStyle = false
                    session.choose(tool)
                }
                .help(tool == .line ? "Line (L) · Drag a segment, or click vertices and press Return" :
                      "\(tool.title) (\(tool.key.uppercased()))")
            }
            separator
            if let kind = styleKind, session.inspectorKind == nil {
                Button {
                    showsStyle.toggle()
                } label: {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: currentStyle(for: kind).strokeColor))
                        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.35)) }
                        .frame(width: 15, height: 15)
                        .frame(width: 30, height: 28)
                }
                .buttonStyle(ReaderButtonStyle(isSelected: showsStyle))
                .accessibilityLabel("Annotation Style")
                .help("Annotation Style")
                .popover(isPresented: $showsStyle, arrowEdge: .top) {
                    styleOptions(for: kind)
                }
            }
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

    private func currentStyle(for kind: PDFDrawing.Kind) -> PDFDrawing.Style {
        session.selection.first?.style ?? session.style(for: kind)
    }

    private func styleOptions(for kind: PDFDrawing.Kind) -> some View {
        let style = currentStyle(for: kind)
        return VStack(alignment: .leading, spacing: 10) {
            palette(kind == .text ? "Text Color" : "Stroke Color", current: style.color, fill: false) { color in
                changeStyle(style.setting(\.color, to: color), kind)
            }
            if kind.hasFill {
                palette("Fill", current: style.fill, fill: true) { color in
                    changeStyle(style.setting(\.fill, to: color), kind)
                }
            }
            if kind == .text {
                options("Size", values: [12, 16, 24, 32] as [CGFloat], current: style.fontSize,
                        title: { "\(Int($0)) pt" }) { changeStyle(style.setting(\.fontSize, to: $0), kind) }
                options("Alignment", values: PDFDrawing.TextAlignment.allCases, current: style.alignment,
                        title: { $0.rawValue.capitalized }) { changeStyle(style.setting(\.alignment, to: $0), kind) }
            } else {
                let widths: [CGFloat] = kind == .highlighter ? [6, 10, 16] : [1, 2, 4]
                options("Width", values: widths, current: style.width, title: { "\(Int($0)) pt" }) {
                    changeStyle(style.setting(\.width, to: $0), kind)
                }
            }
            options("Opacity", values: [0.25, 0.35, 0.5, 0.75, 1], current: style.opacity,
                    title: { "\(Int(($0 * 100).rounded()))%" }) {
                changeStyle(style.setting(\.opacity, to: $0), kind)
            }
        }
        .padding(12)
    }

    private func palette(_ title: String, current: PDFMarkupColor?, fill: Bool,
                         change: @escaping (PDFMarkupColor?) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption)
            HStack(spacing: 3) {
                ForEach([nil] + PDFMarkupColor.allCases.map(Optional.some), id: \.self) { color in
                    let name = color?.rawValue.capitalized ?? (fill ? "Transparent" : "Black")
                    Button { change(color) } label: {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(color.map { Color(nsColor: $0.baseColor) } ?? (fill ? .clear : .black))
                            .overlay {
                                if fill, color == nil {
                                    Image(systemName: "slash.circle").font(.caption)
                                }
                            }
                            .frame(width: 15, height: 15)
                            .frame(width: 23, height: 25)
                    }
                    .buttonStyle(ReaderButtonStyle(isSelected: color == current))
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(color == current ? .isSelected : [])
                    .help(name)
                }
            }
        }
    }

    private func options<Value: Hashable>(_ label: String, values: [Value], current: Value,
                                          title: @escaping (Value) -> String, change: @escaping (Value) -> Void) -> some View {
        Picker(label, selection: Binding(get: { current }, set: change)) {
            ForEach(values, id: \.self) { value in Text(title(value)).tag(value) }
        }
        .pickerStyle(.segmented)
    }
}

private extension PDFDrawing.Style {
    func setting<Value>(_ key: WritableKeyPath<Self, Value>, to value: Value) -> Self {
        var next = self
        next[keyPath: key] = value
        return next
    }
}

struct PDFDrawingTextEditor: View {
    let edit: PDFDrawingSession.TextEdit
    let frame: CGRect
    let viewport: CGSize
    let cancel: () -> Void
    let save: (String) -> Void
    @State private var text: String
    @FocusState private var focused: Bool

    init(edit: PDFDrawingSession.TextEdit, frame: CGRect, viewport: CGSize,
         cancel: @escaping () -> Void, save: @escaping (String) -> Void) {
        self.edit = edit
        self.frame = frame
        self.viewport = viewport
        self.cancel = cancel
        self.save = save
        _text = State(initialValue: edit.drawing.text)
    }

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
