import SwiftUI

struct FloatingIconButtonStyle: ButtonStyle {
    var isClose = false

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let isHighlighted = isEnabled && (isHovered || configuration.isPressed)
        configuration.label
            .foregroundStyle(isClose ? Color(red: 0.39, green: 0.07, blue: 0.07) : .primary)
            .background {
                if isClose {
                    Circle()
                        .fill(isHighlighted ? Color(red: 1, green: 0.48, blue: 0.45) :
                                                Color(red: 1, green: 0.36, blue: 0.33))
                        .frame(width: 16, height: 16)
                } else {
                    Circle()
                        .fill(.primary.opacity(isHighlighted ? 0.16 : 0))
                }
            }
            .opacity(isEnabled ? 1 : 0.5)
            .onHover { isHovered = $0 }
    }
}
