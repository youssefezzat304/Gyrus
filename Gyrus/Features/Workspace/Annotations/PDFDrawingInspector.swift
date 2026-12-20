import SwiftUI

struct PDFDrawingInspector: View {
    let kind: PDFDrawing.Kind

    private var title: String {
        if isEditingNoteText { return "Note Text Style" }
        let name = kind == .ellipse ? "Circle" : kind.rawValue.capitalized
        return "\(name) Style"
    }

    let style: PDFDrawing.Style
    let canArrange: Bool
    let changeStyle: (PDFDrawing.Style) -> Void
    var previewStyle: (PDFDrawing.Style) -> Void = { _ in }
    var cancelPreview: () -> Void = {}
    let arrange: (PDFDrawingLayer) -> Void
    let duplicate: () -> Void
    let delete: () -> Void
    let noteLink: String?
    let changeNoteLink: (String?) -> Void
    var isEditingNoteText = false
    @State private var showsLinkEditor = false
    @State private var linkDraft = ""
    @State private var opacityDraft: Double?
    @State private var colorEditor: Bool?
    @State private var colorDraft: PDFDrawing.RGB?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .padding(12)
            WorkspaceDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if kind != .signature {
                        palette(kind == .text || kind == .note ? "Text Color" : "Stroke", isFill: false)
                        if kind.hasFill { palette("Background", isFill: true) }
                        if kind == .note && !isEditingNoteText {
                            noteControls
                        } else if kind == .text || isEditingNoteText {
                            textControls
                        } else {
                            strokeControls
                        }
                        if kind == .arrow { arrowControls }
                    }
                    opacityControl
                    if kind != .pen { layerControls }
                    if kind == .signature {
                        HStack {
                            ReaderButton("Duplicate Signature", symbol: "square.on.square", action: duplicate)
                            ReaderButton("Delete Signature", symbol: "trash", action: delete)
                        }
                    } else if kind == .note && !isEditingNoteText { noteActions }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private var strokeControls: some View {
        VStack(alignment: .leading, spacing: 15) {
            let widths: [CGFloat] = kind == .highlighter ? [6, 10, 16] : [1, 2, 4]
            choices("Stroke Width", items: widths, current: style.width,
                    names: { "\(Int($0)) pt" }, change: { update(\.width, $0) }) { width in
                Capsule().frame(width: 16, height: min(width, 5))
            }
            if kind == .pen {
                choices("Pressure", items: [false, true], current: style.variablePressure == true,
                        names: { $0 ? "Variable Width" : "Uniform Width" },
                        change: { update(\.variablePressure, $0) }) { variable in
                    Image(systemName: "waveform.path").fontWeight(variable ? .bold : .regular)
                }
            } else if kind != .highlighter {
                choices("Stroke Style", items: PDFDrawing.StrokePattern.allCases,
                        current: style.strokePattern ?? .solid, names: { $0.rawValue.capitalized },
                        change: { update(\.strokePattern, $0) }) { pattern in
                    Canvas { context, size in
                        var path = Path()
                        path.move(to: CGPoint(x: 2, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width - 2, y: size.height / 2))
                        context.stroke(path, with: .foreground,
                                       style: StrokeStyle(lineWidth: 1.5, lineCap: .round,
                                                          dash: pattern.dashLengths(width: 1)))
                    }
                    .frame(width: 20, height: 12)
                }
                choices("Roughness", items: PDFDrawing.Roughness.allCases,
                        current: style.roughness ?? .clean, names: { $0.rawValue.capitalized },
                        change: { update(\.roughness, $0) }) { roughness in
                    Image(systemName: roughness == .clean ? "minus" : roughness == .sketch ? "waveform.path" : "scribble")
                }
                if kind.supportsRoundedEdges {
                    choices("Edges", items: [false, true], current: style.roundedEdges == true,
                            names: { $0 ? "Rounded" : "Sharp" }, change: { update(\.roundedEdges, $0) }) { rounded in
                        Image(systemName: rounded ? "app" : "rectangle")
                    }
                }
            }
        }
    }

    private var noteControls: some View {
        VStack(alignment: .leading, spacing: 15) {
            choices("Sloppiness", items: PDFDrawing.Roughness.allCases,
                    current: style.roughness ?? .clean, names: { $0.rawValue.capitalized },
                    change: { update(\.roughness, $0) }) { roughness in
                Image(systemName: roughness == .clean ? "minus" : roughness == .sketch ? "waveform.path" : "scribble")
            }
            choices("Edges", items: [false, true], current: style.roundedEdges == true,
                    names: { $0 ? "Rounded" : "Sharp" }, change: { update(\.roundedEdges, $0) }) { rounded in
                Image(systemName: rounded ? "app" : "rectangle")
            }
        }
    }

    private var noteActions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Actions").font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                ReaderButton("Duplicate Note", symbol: "square.on.square", action: duplicate)
                    .help("Duplicate Note")
                ReaderButton("Delete Note", symbol: "trash", action: delete)
                    .help("Delete Note")
                ReaderButton(noteLink == nil ? "Add Link" : "Edit Link", symbol: "link") {
                    linkDraft = noteLink ?? ""
                    showsLinkEditor = true
                }
                .help("Attach a link. Command-click the note to open it.")
                .popover(isPresented: $showsLinkEditor) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Note Link").font(.headline)
                        TextField("https://example.com", text: $linkDraft)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Note URL")
                        HStack {
                            Button("Remove Link") {
                                changeNoteLink(nil)
                                showsLinkEditor = false
                            }.disabled(noteLink == nil)
                            Spacer()
                            Button("Save") {
                                changeNoteLink(validNoteURL?.absoluteString)
                                showsLinkEditor = false
                            }
                            .disabled(validNoteURL == nil)
                            .keyboardShortcut(.defaultAction)
                        }
                    }
                    .padding(16)
                    .frame(width: 300)
                }
            }
            .disabled(!canArrange)
        }
    }

    private var validNoteURL: URL? {
        let text = linkDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        if url.scheme != "mailto", url.host?.isEmpty != false { return nil }
        return url
    }

    private var arrowControls: some View {
        VStack(alignment: .leading, spacing: 15) {
            choices("Arrow Type", items: PDFDrawing.ArrowRoute.allCases,
                    current: style.arrowRoute ?? .straight, names: { $0.rawValue.capitalized },
                    change: { update(\.arrowRoute, $0) }) { route in
                Image(systemName: route == .straight ? "arrow.up.right" :
                       route == .curved ? "arrow.turn.up.right" : "arrow.right.to.line")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Arrowheads").font(.subheadline.weight(.medium))
                HStack {
                    arrowheadPicker("Start", value: style.startArrowhead ?? .none) { update(\.startArrowhead, $0) }
                    arrowheadPicker("End", value: style.endArrowhead ?? .filled) { update(\.endArrowhead, $0) }
                }
            }
        }
    }

    private func arrowheadPicker(_ title: String, value: PDFDrawing.Arrowhead,
                                 change: @escaping (PDFDrawing.Arrowhead) -> Void) -> some View {
        Picker(title, selection: Binding(get: { value }, set: change)) {
            ForEach(PDFDrawing.Arrowhead.allCases, id: \.self) { head in
                Text(head.rawValue.capitalized).tag(head)
            }
        }
        .pickerStyle(.menu)
    }

    private var textControls: some View {
        VStack(alignment: .leading, spacing: 15) {
            choices("Font Family", items: PDFDrawing.FontFamily.allCases,
                    current: style.fontFamily ?? .sans, names: { $0.rawValue.capitalized },
                    change: { update(\.fontFamily, $0) }) { family in
                Text("Aa").font(Font(family.font(size: 14)))
            }
            choices("Font Size", items: [CGFloat(12), 16, 24, 32], current: style.fontSize,
                    names: { "\(Int($0)) pt" }, change: { update(\.fontSize, $0) }) { size in
                Text(size == 12 ? "S" : size == 16 ? "M" : size == 24 ? "L" : "XL")
            }
            choices("Text Align", items: PDFDrawing.TextAlignment.allCases, current: style.alignment,
                    names: { $0.rawValue.capitalized }, change: { update(\.alignment, $0) }) { alignment in
                Image(systemName: "text.align" + alignment.rawValue)
            }
            if isEditingNoteText {
                choices("Vertical Align", items: PDFDrawing.VerticalTextAlignment.allCases,
                        current: style.verticalAlignment ?? .top, names: { $0.rawValue.capitalized },
                        change: { update(\.verticalAlignment, $0) }) { alignment in
                    Image(systemName: alignment.symbol)
                }
            }
        }
    }

    private var layerControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Layers").font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                ForEach(PDFDrawingLayer.allCases, id: \.self) { action in
                    ReaderButton(action.title, symbol: action.symbol) { arrange(action) }
                        .help(action.title)
                }
            }
            .disabled(!canArrange)
        }
    }

    private var opacityControl: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Opacity").font(.subheadline.weight(.medium))
            Slider(value: Binding(get: { opacityDraft ?? style.opacity }, set: { value in
                if opacityDraft != nil { opacityDraft = value } else { update(\.opacity, value) }
            }), in: 0...1, onEditingChanged: { editing in
                if editing {
                    opacityDraft = style.opacity
                } else if let value = opacityDraft {
                    opacityDraft = nil
                    update(\.opacity, value)
                }
            })
            .accessibilityLabel("Opacity")
            .accessibilityValue((opacityDraft ?? style.opacity).formatted(.percent.precision(.fractionLength(0))))
            HStack {
                Text("0%")
                Spacer()
                Text((opacityDraft ?? style.opacity).formatted(.percent.precision(.fractionLength(0))))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func palette(_ title: String, isFill: Bool) -> some View {
        let current = isFill ? style.fill : style.color
        let custom = isFill ? style.customFill : style.customStroke
        let presets: [PDFMarkupColor?] = isFill ?
            (kind == .note ? (isEditingNoteText ? [nil, .yellow, .pink, .green, .blue, .orange] :
                [.yellow, .pink, .green, .blue, .orange]) : [nil, .pink, .green, .blue, .yellow]) :
            [nil, .red, .green, .blue, .orange]
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium))
            HStack(spacing: 4) {
                ForEach(presets, id: \.self) { color in
                    let selected = custom == nil && color == current
                    let name = color?.rawValue.capitalized ?? (isFill ? "Transparent" : "Black")
                    Button {
                        var next = style
                        if isFill {
                            next.fill = color
                            next.customFill = nil
                        } else {
                            next.color = color
                            next.customStroke = nil
                        }
                        changeStyle(next)
                    } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(presetColor(color, isFill: isFill))
                            .overlay {
                                if isFill && color == nil { Image(systemName: "slash.circle").font(.caption) }
                            }
                            .frame(width: 19, height: 19)
                            .frame(width: 25, height: 27)
                    }
                    .buttonStyle(ReaderButtonStyle(isSelected: selected, selectionColor: Color(nsColor: .systemTeal)))
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(name)
                }
                Spacer(minLength: 0)
                let initial = kind == .note && isFill && (!isEditingNoteText || custom != nil || current != nil) ?
                    PDFDrawing.noteBackgroundColor(for: style) : custom?.color ?? current?.baseColor ?? (isFill ? .white : .black)
                Button {
                    colorDraft = nil
                    colorEditor = isFill
                } label: {
                    Image(systemName: "paintpalette")
                        .foregroundStyle(Color(nsColor: custom?.color ?? initial))
                }
                .buttonStyle(ReaderButtonStyle(isSelected: false))
                .help(isFill ? "Custom Background Color" : "Custom Color")
                .popover(isPresented: Binding(get: { colorEditor == isFill }, set: { if !$0 { cancelColor() } })) {
                    VStack(alignment: .leading, spacing: 12) {
                        ColorPicker(isFill ? "Background Color" : "Color", selection: Binding(get: {
                            Color(nsColor: colorDraft?.color ?? initial)
                        }, set: { value in
                            guard let rgb = PDFDrawing.RGB(NSColor(value)) else { return }
                            if rgb == PDFDrawing.RGB(initial) {
                                colorDraft = nil
                                cancelPreview()
                            } else {
                                colorDraft = rgb
                                previewStyle(colorStyle(rgb, isFill: isFill))
                            }
                        }), supportsOpacity: false)
                        HStack {
                            Button("Cancel", role: .cancel, action: cancelColor)
                            Spacer()
                            Button("Apply") {
                                guard let rgb = colorDraft else { return }
                                changeStyle(colorStyle(rgb, isFill: isFill))
                                colorDraft = nil
                                cancelPreview()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(colorDraft == nil)
                        }
                    }
                    .padding(12)
                    .frame(width: 220)
                }
            }
        }
    }

    private func colorStyle(_ color: PDFDrawing.RGB, isFill: Bool) -> PDFDrawing.Style {
        var next = style
        if isFill { next.customFill = color } else { next.customStroke = color }
        return next
    }

    private func cancelColor() {
        colorDraft = nil
        colorEditor = nil
        cancelPreview()
    }

    private func presetColor(_ color: PDFMarkupColor?, isFill: Bool) -> Color {
        if kind == .note && isFill && color != nil {
            return Color(nsColor: PDFDrawing.noteBackgroundColor(for: .init(fill: color)))
        }
        return color.map { Color(nsColor: $0.baseColor) } ?? (isFill ? .clear : .black)
    }

    private func choices<Value: Hashable, Icon: View>(_ title: String, items: [Value], current: Value,
                                          names: @escaping (Value) -> String, change: @escaping (Value) -> Void,
                                          @ViewBuilder icon: @escaping (Value) -> Icon) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                ForEach(items, id: \.self) { value in
                    let name = names(value)
                    Button { change(value) } label: {
                        icon(value).frame(width: 34, height: 28)
                    }
                    .buttonStyle(ReaderButtonStyle(isSelected: current == value, selectionColor: Color(nsColor: .systemTeal)))
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(current == value ? .isSelected : [])
                    .help(name)
                }
            }
        }
    }

    private func update<Value>(_ key: WritableKeyPath<PDFDrawing.Style, Value>, _ value: Value) {
        var next = style
        next[keyPath: key] = value
        changeStyle(next)
    }
}

// Use the inspector's real native ancestor to classify clicks. A separate background marker
// can be detached or replaced as SwiftUI rebuilds the sidebar during an edit.
struct PDFDrawingInspectorHost: NSViewRepresentable {
    let content: PDFDrawingInspector

    func makeNSView(context: Context) -> PDFDrawingInspectorHostingView {
        PDFDrawingInspectorHostingView(rootView: rootView(context: context))
    }

    func updateNSView(_ view: PDFDrawingInspectorHostingView, context: Context) {
        view.rootView = rootView(context: context)
    }

    private func rootView(context: Context) -> AnyView {
        AnyView(content.environment(\.self, context.environment))
    }
}

final class PDFDrawingInspectorHostingView: NSHostingView<AnyView> {}
