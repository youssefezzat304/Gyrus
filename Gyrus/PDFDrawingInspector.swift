import SwiftUI

struct PDFDrawingInspector: View {
    let kind: PDFDrawing.Kind

    private var title: String {
        let name = kind == .ellipse ? "Circle" : kind.rawValue.capitalized
        return "\(name) Style"
    }

    private var preferredHeight: CGFloat {
        switch kind {
        case .arrow: 630
        case .rectangle, .diamond, .line: 580
        case .ellipse: 520
        case .pen, .text: 395
        case .highlighter: 340
        }
    }

    let style: PDFDrawing.Style
    let viewport: CGSize
    let canArrange: Bool
    @Binding var savedOrigin: CGPoint?
    let changeStyle: (PDFDrawing.Style) -> Void
    let arrange: (PDFDrawingLayer) -> Void
    @GestureState private var translation = CGSize.zero
    @State private var opacityDraft: Double?

    var body: some View {
        let size = CGSize(width: min(250, max(1, viewport.width - 24)),
                          height: min(preferredHeight, max(1, viewport.height - 24)))
        let origin = savedOrigin ?? CGPoint(x: viewport.width - size.width - 12, y: 12)
        let position = constrained(origin, movedBy: translation, size: size)
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .contentShape(Rectangle())
            .pointerStyle(translation == .zero ? .grabIdle : .grabActive)
            .gesture(DragGesture(coordinateSpace: .global)
                .updating($translation) { value, state, _ in state = value.translation }
                .onEnded { value in savedOrigin = constrained(origin, movedBy: value.translation, size: size) })
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    palette(kind == .text ? "Text Color" : "Stroke", isFill: false)
                    if kind.hasFill { palette("Background", isFill: true) }
                    if kind == .text {
                        textControls
                    } else {
                        strokeControls
                    }
                    if kind == .arrow { arrowControls }
                    opacityControl
                    if kind != .pen { layerControls }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.13)).allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.23), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .position(x: position.x + size.width / 2, y: position.y + size.height / 2)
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
                Image(systemName: "text.align" + alignment.rawValue.capitalized)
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

    private func constrained(_ origin: CGPoint, movedBy shift: CGSize, size: CGSize) -> CGPoint {
        CGPoint(x: min(max(12, origin.x + shift.width), max(12, viewport.width - size.width - 12)),
                y: min(max(12, origin.y + shift.height), max(12, viewport.height - size.height - 12)))
    }

    private var opacityControl: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Opacity").font(.subheadline.weight(.medium))
            Slider(value: Binding(get: { opacityDraft ?? style.opacity }, set: { value in
                if opacityDraft != nil { opacityDraft = value } else { update(\.opacity, value) }
            }), in: 0...1, step: 0.01, onEditingChanged: { editing in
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
        let presets: [PDFMarkupColor?] = isFill ? [nil, .pink, .green, .blue, .yellow] : [nil, .red, .green, .blue, .orange]
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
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
                            .fill(color.map { Color(nsColor: $0.baseColor) } ?? (isFill ? .clear : .black))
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
                ColorPicker(isFill ? "Custom Background Color" : "Custom Stroke Color",
                            selection: Binding(get: {
                                Color(nsColor: custom?.color ?? current?.baseColor ?? (isFill ? .white : .black))
                            }, set: { value in
                                guard let rgb = PDFDrawing.RGB(NSColor(value)) else { return }
                                if isFill { update(\.customFill, rgb) } else { update(\.customStroke, rgb) }
                            }), supportsOpacity: false)
                    .labelsHidden()
            }
        }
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
