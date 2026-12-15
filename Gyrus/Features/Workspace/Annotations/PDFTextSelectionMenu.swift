import SwiftUI

struct PDFTextSelectionMenu: View {
    let actions: PDFTextSelectionActions
    @Binding var styles: [PDFTextMarkup: PDFMarkupStyle]
    let overlayRegions: WorkspaceOverlayRegions
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                action("Copy", symbol: "square.on.square", perform: actions.copy)
                action("Search", symbol: "magnifyingglass", perform: actions.searchSelection)
                    .accessibilityLabel("Search for Selected Text")
            }
            WorkspaceDivider()
            ForEach(PDFTextMarkup.allCases, id: \.self) { markup in
                palette(for: markup)
            }
            WorkspaceDivider()
            HStack(spacing: 4) {
                action("Comment", symbol: "bubble.left", perform: actions.canAnnotate ? actions.comment : nil)
                action("Erase Markup", symbol: "eraser", perform: actions.erase)
            }
        }
        .padding(8)
        .fixedSize()
        .background { WorkspaceSurface(kind: .floating, radius: 12) }
        .background {
            let shape = RoundedRectangle(cornerRadius: 12)
            shape.fill(.clear)
                .contentShape(shape)
                .onTapGesture { }
                .accessibilityHidden(true)
        }
        .background { OverlayRegionAnchor(regions: overlayRegions, radius: 12, textSelectionMenu: true) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selected text actions menu")
        .onExitCommand(perform: dismiss)
    }

    private func action(_ title: String, symbol: String, perform: (() -> Void)?) -> some View {
        Button {
            dismiss()
            perform?()
        } label: {
            Label(title, systemImage: symbol)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 6)
                .frame(minHeight: 28)
        }
        .buttonStyle(ReaderButtonStyle(isSelected: false))
        .disabled(perform == nil)
    }

    private func palette(for markup: PDFTextMarkup) -> some View {
        let current = styles[markup] ?? markup.defaultStyle
        return VStack(alignment: .leading, spacing: 2) {
            Label(markup.rawValue, systemImage: markup.symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 2) {
                ForEach(PDFMarkupColor.allCases, id: \.self) { color in
                    Button {
                        let style = PDFMarkupStyle(color: color, stroke: current.stroke)
                        styles[markup] = style
                        actions.applyMarkup(markup, style, true)
                    } label: {
                        PDFMarkupSwatch(color: color, isSelected: current.color == color)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(ReaderButtonStyle(isSelected: false))
                    .accessibilityLabel("\(markup.rawValue), \(color.rawValue.capitalized)")
                    .accessibilityAddTraits(current.color == color ? .isSelected : [])
                    .help(color.rawValue.capitalized)
                }
            }
            .disabled(!actions.canAnnotate)
        }
    }
}

struct PDFTextSelectionMenuLayout: Layout {
    let anchor: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let menu = subviews.first else { return }
        let size = menu.sizeThatFits(.unspecified)
        let inset: CGFloat = 8
        let gap: CGFloat = 6
        let spaceBelow = bounds.height - anchor.maxY - gap - inset
        let spaceAbove = anchor.minY - gap - inset
        let preferredY = spaceBelow >= size.height || spaceBelow >= spaceAbove ?
            anchor.maxY + gap : anchor.minY - gap - size.height
        let preferredX = anchor.midX + size.width + inset <= bounds.width ? anchor.midX : anchor.midX - size.width
        let x = max(inset, min(preferredX, bounds.width - size.width - inset))
        let y = max(inset, min(preferredY, bounds.height - size.height - inset))
        menu.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), anchor: .topLeading,
                   proposal: ProposedViewSize(size))
    }
}
