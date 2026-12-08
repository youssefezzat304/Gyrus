import SwiftUI

/// Direct manipulation inside the tab strip; no system drag session or detached preview.
struct DocumentTabBar: View {
    let tabs: [OpenedPDF]
    let selectedID: UUID?
    let select: (OpenedPDF) -> Void
    let close: (OpenedPDF) -> Void
    let reorder: (UUID, UUID, Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var widths: [UUID: CGFloat] = [:]
    @State private var sliding: DocumentTabSlide?

    private var animation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.16) }

    // Derive slots from measured widths, never from transformed/animated screen frames.
    // Otherwise the held tab's own offset feeds back into the next drag update.
    private var frames: [UUID: CGRect] {
        var x: CGFloat = 16
        var result: [UUID: CGRect] = [:]
        for tab in tabs {
            let width = widths[tab.id] ?? 0
            result[tab.id] = CGRect(x: x, y: 4, width: width, height: 32)
            x += width + 4
        }
        return result
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(tabs) { tab in
                        WorkspaceDocumentTab(tab: tab, selected: tab.id == selectedID,
                            select: { if sliding == nil { select(tab) } }, close: { close(tab) },
                            slide: { updateSlide(tab, value: $0) }, endSlide: endSlide)
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(key: DocumentTabWidths.self, value: [tab.id: geometry.size.width])
                                }
                            }
                            .offset(x: sliding?.id == tab.id ? sliding!.offset(in: frames) : 0)
                            .zIndex(sliding?.id == tab.id ? 1 : 0)
                            // The held tab follows the pointer immediately while neighbors slide.
                            .transaction { if sliding?.id == tab.id { $0.animation = nil } }
                            .id(tab.id)
                            .accessibilityAction(named: Text("Move Tab Left")) { move(tab, by: -1) }
                            .accessibilityAction(named: Text("Move Tab Right")) { move(tab, by: 1) }
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 40)
                .coordinateSpace(name: "documentTabs")
                .onPreferenceChange(DocumentTabWidths.self) { widths = $0 }
                .animation(animation, value: tabs.map(\.id))
            }
            .scrollIndicators(.hidden)
            .accessibilityLabel("Document tabs")
            .onChange(of: selectedID, initial: true) { _, id in
                if sliding == nil, let id { proxy.scrollTo(id) }
            }
        }
        .onChange(of: tabs.map(\.id)) { _, ids in
            if let sliding, !ids.contains(sliding.id) { self.sliding = nil }
        }
    }

    private func updateSlide(_ tab: OpenedPDF, value: DragGesture.Value) {
        guard let frame = frames[tab.id] else { return }
        if sliding == nil {
            sliding = DocumentTabSlide(id: tab.id, origin: frame.minX, width: frame.width)
            select(tab)
        }
        guard sliding?.id == tab.id else { return }
        sliding?.translation = value.translation.width
        guard let sliding,
              let destination = DocumentTabOrdering.destination(tabs.map(\.id), frames: frames,
                  moving: tab.id, center: sliding.origin + sliding.translation + sliding.width / 2) else { return }
        reorder(tab.id, destination.id, destination.after)
    }

    private func endSlide() {
        withAnimation(animation) { sliding = nil }
    }

    private func move(_ tab: OpenedPDF, by delta: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }),
              tabs.indices.contains(index + delta) else { return }
        reorder(tab.id, tabs[index + delta].id, delta > 0)
    }
}

private struct DocumentTabWidths: PreferenceKey {
    static let defaultValue: [UUID: CGFloat] = [:]
    static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

// Flat document navigation; elevation and lighting belong to the navigation rail.
private struct WorkspaceDocumentTab: View {
    let tab: OpenedPDF
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
    let slide: (DragGesture.Value) -> Void
    let endSlide: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    private var showsClose: Bool { selected || hovered }
    private var colors: WorkspaceColors { WorkspaceColors(dark: scheme == .dark) }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) {
                HStack(spacing: 6) {
                    Text(tab.filename)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? colors.text : colors.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if tab.hasChanges {
                        Circle().fill(colors.secondary).frame(width: 5, height: 5)
                    }
                }
                .frame(minWidth: 80, maxWidth: 260, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(tab.hasChanges ? "Unsaved changes" : "")
            .accessibilityAction(named: Text("Close Tab"), close)
            .help(tab.filename)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(colors.secondary)
                    .frame(width: 20, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(showsClose ? 1 : 0)
            .allowsHitTesting(showsClose)
            .disabled(!showsClose)
            .accessibilityHidden(!showsClose)
            .accessibilityLabel("Close \(tab.filename)")
            .help("Close \(tab.filename)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? colors.panel : colors.text.opacity(hovered ? 0.025 : 0))
                .overlay(alignment: .top) {
                    if selected {
                        Color.white.opacity(scheme == .dark ? 0.06 : 0.7)
                            .frame(height: 1).padding(.horizontal, 6)
                    }
                }
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onHover { hovered = $0 }
        .simultaneousGesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named("documentTabs"))
                .onChanged(slide)
                .onEnded { _ in endSlide() }
        )
    }
}

