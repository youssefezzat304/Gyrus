import AppKit
import SwiftUI

private struct WorkspaceStyleKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var workspaceStyled: Bool {
        get { self[WorkspaceStyleKey.self] }
        set { self[WorkspaceStyleKey.self] = newValue }
    }
}

struct WorkspaceColors {
    let dark: Bool
    private func color(_ darkValue: UInt32, _ lightValue: UInt32) -> Color {
        Color(nsColor: native(dark ? darkValue : lightValue))
    }
    private func native(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
    }
    var shell: Color { color(0x111314, 0xE9EDEE) }
    var rail: Color { color(0x151718, 0xE1E6E7) }
    var panel: Color { color(0x1B1E20, 0xF5F7F7) }
    var raised: Color { color(0x292D30, 0xFFFFFF) }
    var field: Color { color(0x131617, 0xE8EDEE) }
    var text: Color { color(0xF2F4F4, 0x1C2427) }
    var secondary: Color { color(0xA7AFB2, 0x526168) }
    var accent: Color { color(0x62B8B0, 0x237C75) }
    var tabGroupWell: Color { color(0x000000, 0xD9DFE1) }
    var tabGroupActiveTop: Color { color(0x303030, 0xFFFFFF) }
    var tabGroupActiveBottom: Color { color(0x262626, 0xF5F7F7) }
    var tabGroupText: Color { color(0xF5F5F5, 0x1C2427) }
    var tabGroupSecondary: Color { color(0xB8B8B8, 0x526168) }
    var tabGroupDivider: Color { color(0x737373, 0xAFB8BB) }
    var canvas: NSColor { native(dark ? 0x121516 : 0xDCE2E4) }
    var edge: Color { (dark ? Color.white : .black).opacity(dark ? 0.08 : 0.10) }
}

struct WorkspaceScope: ViewModifier {
    let enabled: Bool
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let colors = WorkspaceColors(dark: scheme == .dark)
        content
            .environment(\.workspaceStyled, enabled)
            .tint(enabled ? colors.accent : .accentColor)
            .foregroundStyle(enabled ? colors.text : .primary)
            .background(enabled ? colors.shell : Color(nsColor: .controlBackgroundColor))
    }
}

struct WorkspaceSurface: View {
    enum Kind { case raised, field, floating }
    var kind = Kind.raised
    var radius: CGFloat = 6
    var castsShadow = true
    var drawsBorder = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let colors = WorkspaceColors(dark: scheme == .dark)
        let shape = RoundedRectangle(cornerRadius: radius)
        shape.fill(kind == .field ? colors.field : kind == .floating ? colors.panel : colors.raised)
            .overlay {
                if drawsBorder {
                    shape.strokeBorder(contrast == .increased ? colors.secondary : colors.edge, lineWidth: 1)
                }
            }
            .overlay {
                if drawsBorder && kind != .field && !reduceTransparency && contrast != .increased {
                    shape.strokeBorder(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.08 : 0.5), .clear],
                                                      startPoint: .top, endPoint: .bottom), lineWidth: 1)
                }
            }
            .compositingGroup()
            .shadow(color: .black.opacity(kind == .floating && castsShadow ? (scheme == .dark ? 0.26 : 0.10) : 0),
                    radius: kind == .floating ? 3 : 0, y: kind == .floating ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct WorkspaceRailSelection: ViewModifier {
    let selected: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        let colors = WorkspaceColors(dark: scheme == .dark)
        content.background {
            if selected {
                WorkspaceSurface()
                    .overlay(alignment: .leading) {
                        if active && !reduceTransparency && contrast != .increased {
                            RadialGradient(colors: [colors.accent.opacity(scheme == .dark ? 0.16 : 0.05), .clear],
                                           center: .leading, startRadius: 0, endRadius: 18)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .overlay(alignment: .leading) {
                        Capsule().fill(colors.accent.opacity(active ? 1 : 0.55)).frame(width: 2, height: 16)
                    }
                    .shadow(color: .black.opacity(scheme == .dark ? 0.18 : 0.06), radius: 3, y: 1)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct WorkspacePanel: ViewModifier {
    @Environment(\.workspaceStyled) private var styled
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.background(styled ? WorkspaceColors(dark: scheme == .dark).panel : .clear)
    }
}

/// Inset sidebar card. The compact shadow fades within its canvas gutters.
struct WorkspaceFloatingSidebar: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .frame(maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .background { WorkspaceSurface(kind: .floating, radius: 16, drawsBorder: false) }
            .background {
                // Catch clicks on empty card space without competing with its controls.
                RoundedRectangle(cornerRadius: 16)
                    .fill(.clear)
                    .contentShape(RoundedRectangle(cornerRadius: 16))
                    .onTapGesture { }
            }
            .overlay {
                // The card border must sit above opaque scroll views and inspector content.
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(contrast == .increased
                        ? WorkspaceColors(dark: scheme == .dark).secondary
                        : (scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)),
                        lineWidth: contrast == .increased ? 2 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

struct WorkspaceDivider: View {
    var vertical = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        WorkspaceColors(dark: scheme == .dark).edge
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

struct WorkspaceFocus: ViewModifier {
    let focused: Bool
    @Environment(\.workspaceStyled) private var styled
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.overlay {
            if styled && focused {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(WorkspaceColors(dark: scheme == .dark).accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct WorkspaceActionButtonStyle: ButtonStyle {
    enum Role { case primary, secondary }
    var role = Role.secondary
    var backgroundColor: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        ActionBody(configuration: configuration, role: role, backgroundColor: backgroundColor)
    }

    private struct ActionBody: View {
        let configuration: Configuration
        let role: Role
        let backgroundColor: Color?
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.isFocused) private var focused
        @State private var hovered = false

        var body: some View {
            let colors = WorkspaceColors(dark: scheme == .dark)
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .symbolRenderingMode(.monochrome)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .foregroundStyle(role == .primary && enabled ? (scheme == .dark ? colors.shell : .white) : colors.text.opacity(enabled ? 1 : 0.4))
                .background {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(enabled ? (backgroundColor ?? (role == .primary ? colors.accent : colors.raised)) : colors.raised)
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(colors.text.opacity(enabled && (hovered || configuration.isPressed) ? (configuration.isPressed ? 0.10 : 0.04) : 0))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(contrast == .increased ? colors.secondary : colors.edge, lineWidth: 1)
                        }
                }
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(colors.accent, lineWidth: 2)
                            .padding(-3).allowsHitTesting(false)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}
