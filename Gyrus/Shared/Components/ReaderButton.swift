import SwiftUI

struct ReaderButton: View {
    @Environment(\.workspaceStyled) private var workspaceStyled
    let title: String
    let symbol: String
    let isSelected: Bool
    let selectionColor: Color
    let circularHighlightSize: CGFloat?
    let action: (() -> Void)?

    init(_ title: String, symbol: String, isSelected: Bool = false, selectionColor: Color = .primary,
         circularHighlightSize: CGFloat? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.isSelected = isSelected
        self.selectionColor = selectionColor
        self.circularHighlightSize = circularHighlightSize
        self.action = action
    }

    var body: some View {
        Button {
            action?()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .padding(.horizontal, 5)
                .frame(minWidth: workspaceStyled ? 32 : 28, minHeight: workspaceStyled ? 32 : 28)
                .symbolRenderingMode(.monochrome)
                .fixedSize()
        }
        .buttonStyle(ReaderButtonStyle(isSelected: isSelected, selectionColor: selectionColor,
                                       circularHighlightSize: circularHighlightSize))
        .foregroundStyle(action == nil ? .secondary : .primary)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(action == nil)
    }
}

struct ReaderButtonStyle: ButtonStyle {
    let isSelected: Bool
    var selectionColor: Color = .primary
    var showsHover = true
    var circularHighlightSize: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(ReaderButtonBackground(isSelected: isSelected, isPressed: configuration.isPressed,
                                             selectionColor: selectionColor, showsHover: showsHover,
                                             circularHighlightSize: circularHighlightSize))
    }
}

struct ReaderButtonBackground: ViewModifier {
    var isSelected = false
    var isPressed = false
    var selectionColor: Color = .primary
    var showsHover = true
    var circularHighlightSize: CGFloat? = nil
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @Environment(\.workspaceStyled) private var workspaceStyled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(isEnabled ? 1 : 0.4)
            .background {
                if let size = circularHighlightSize {
                    Circle()
                        .fill(workspaceStyled ? workspaceHighlight : .primary.opacity(backgroundOpacity))
                        .frame(width: size, height: size)
                } else if workspaceStyled {
                    let colors = WorkspaceColors(dark: scheme == .dark)
                    if isSelected {
                        WorkspaceSurface()
                            .overlay {
                                if selectionColor != .primary {
                                    RoundedRectangle(cornerRadius: 6).fill(colors.accent.opacity(0.12))
                                }
                            }
                            .allowsHitTesting(false)
                    } else {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(workspaceHighlight)
                    }
                } else {
                    RoundedRectangle(cornerRadius: 5)
                        .fill((isSelected ? selectionColor : .primary).opacity(backgroundOpacity))
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .animation(workspaceStyled && !reduceMotion ? .easeOut(duration: isSelected ? 0.16 : 0.12) : nil, value: isHovered)
            .animation(workspaceStyled && !reduceMotion ? .easeOut(duration: 0.16) : nil, value: isSelected)
    }

    private var workspaceHighlight: Color {
        let opacity = isEnabled && (isPressed || (showsHover && isHovered)) ? (isPressed ? 0.08 : 0.04) : 0
        return WorkspaceColors(dark: scheme == .dark).text.opacity(opacity)
    }

    private var backgroundOpacity: Double {
        if isEnabled && ((showsHover && isHovered) || isPressed) {
            return isSelected || isPressed ? 0.22 : 0.10
        }
        return isSelected ? 0.15 : 0
    }
}

