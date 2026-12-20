import SwiftUI

/// Direct manipulation inside the tab strip; no system drag session or detached preview.
struct DocumentTabBar: View {
    let tabs: [OpenedDocument]
    let selectedID: UUID?
    let select: (OpenedDocument) -> Void
    let close: (OpenedDocument) -> Void
    let reorder: (UUID, UUID, Bool) -> Void
    var splitIDs: [UUID] = []
    var dragIntoWorkspace: (UUID, CGPoint, Bool) -> Void = { _, _, _ in }
    @State private var dragPoint: CGPoint?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var widths: [UUID: CGFloat] = [:]
    @State private var sliding: DocumentTabSlide?
    @State private var scrollPosition = ScrollPosition(idType: UUID.self)
    @State private var scrollGeometry = DocumentTabScrollGeometry()
    @State private var stripWidth: CGFloat = 0
    @Namespace private var selectionAnimation

    private let tabPadding: CGFloat = 16
    private var animation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.16) }
    private var showsScrollArrows: Bool { stripWidth > 0 && scrollGeometry.contentWidth > stripWidth + 0.5 }

    // Derive slots from measured widths, never from transformed/animated screen frames.
    // Otherwise the held tab's own offset feeds back into the next drag update.
    private var frames: [UUID: CGRect] {
        var x = tabPadding
        var result: [UUID: CGRect] = [:]
        for tab in tabs {
            let width = widths[tab.id] ?? 0
            result[tab.id] = CGRect(x: x, y: 4, width: width, height: 32)
            x += width + 4
        }
        return result
    }

    private var units: [[UUID]] { DocumentTabOrdering.units(tabs.map(\.id), group: splitIDs) }

    private var dragFrames: [UUID: CGRect] {
        var result = frames
        for unit in units {
            let rect = unit.compactMap { frames[$0] }.reduce(CGRect.null) { $0.union($1) }
            for id in unit { result[id] = rect }
        }
        return result
    }

    private func isSliding(_ id: UUID) -> Bool {
        guard let sliding else { return false }
        return sliding.id == id || (splitIDs.contains(sliding.id) && splitIDs.contains(id))
    }

    var body: some View {
        HStack(spacing: 0) {
            if showsScrollArrows { scrollArrow(.leading) }
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(tabs) { tab in
                        WorkspaceDocumentTab(tab: tab, selected: tab.id == selectedID, inSplit: splitIDs.contains(tab.id),
                            selectionNamespace: selectionAnimation, animatesSelection: !reduceMotion && sliding == nil,
                            select: { if sliding == nil { select(tab) } }, close: { close(tab) },
                            slide: { updateSlide(tab, value: $0) }, endSlide: endSlide)
                            .background {
                                if splitIDs.contains(tab.id) {
                                    let index = tabs.firstIndex { $0.id == tab.id }!
                                    let joinedLeft = index > 0 && splitIDs.contains(tabs[index - 1].id)
                                    let joinedRight = index + 1 < tabs.count && splitIDs.contains(tabs[index + 1].id)
                                    let groupShape = UnevenRoundedRectangle(topLeadingRadius: joinedLeft ? 0 : 9,
                                        bottomLeadingRadius: joinedLeft ? 0 : 9,
                                        bottomTrailingRadius: joinedRight ? 0 : 9,
                                        topTrailingRadius: joinedRight ? 0 : 9)
                                    groupShape
                                        .fill(WorkspaceColors(dark: colorScheme == .dark).tabGroupWell)
                                        .frame(height: 36)
                                        .padding(.leading, joinedLeft ? -2 : -3)
                                        .padding(.trailing, joinedRight ? -2 : -3)
                                        .allowsHitTesting(false)
                                }
                            }
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(key: DocumentTabWidths.self, value: [tab.id: geometry.size.width])
                                }
                            }
                            .overlay(alignment: .leading) {
                                if splitIDs.contains(tab.id), let index = tabs.firstIndex(where: { $0.id == tab.id }),
                                   index > 0, splitIDs.contains(tabs[index - 1].id) {
                                    WorkspaceColors(dark: colorScheme == .dark).tabGroupDivider
                                        .frame(width: 1, height: 22)
                                        .offset(x: -2)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .offset(x: isSliding(tab.id) ? sliding!.offset(in: dragFrames) : 0)
                            .zIndex(isSliding(tab.id) ? 2 : tab.id == selectedID ? 1 : 0)
                            // The held tab follows the pointer immediately while neighbors slide.
                            .transaction { if isSliding(tab.id) { $0.animation = nil } }
                            .id(tab.id)
                            .accessibilityAction(named: Text("Move Tab Left")) { move(tab, by: -1) }
                            .accessibilityAction(named: Text("Move Tab Right")) { move(tab, by: 1) }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, tabPadding)
                .frame(height: 40)
                .coordinateSpace(name: "documentTabs")
                .onPreferenceChange(DocumentTabWidths.self) { widths = $0 }
                .animation(animation, value: tabs.map(\.id))
                .animation(reduceMotion || sliding != nil ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: selectedID)
            }
            .scrollIndicators(.never)
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: DocumentTabScrollGeometry.self) { geometry in
                DocumentTabScrollGeometry(offset: geometry.contentOffset.x, viewportWidth: geometry.containerSize.width,
                                          contentWidth: geometry.contentSize.width)
            } action: { _, geometry in
                scrollGeometry = geometry
            }
            .accessibilityLabel("Document tabs")
            .onChange(of: selectedID, initial: true) { _, id in
                if sliding == nil, let id { scrollPosition.scrollTo(id: id) }
            }
            if showsScrollArrows { scrollArrow(.trailing) }
        }
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            stripWidth = width
        }
        .onChange(of: tabs.map(\.id)) { _, ids in
            if let sliding, !ids.contains(sliding.id) { self.sliding = nil }
        }
    }

    private func scrollArrow(_ edge: HorizontalEdge) -> some View {
        let isLeft = edge == .leading
        let title = isLeft ? "Scroll tabs left" : "Scroll tabs right"
        let enabled = isLeft ? scrollGeometry.offset > 0.5 : scrollGeometry.maxOffset - scrollGeometry.offset > 0.5
        let action: (() -> Void)? = enabled && sliding == nil ? { scrollTabs(toward: edge) } : nil
        return ReaderButton(title, symbol: isLeft ? "chevron.left" : "chevron.right", action: action)
            .help(title)
    }

    private func scrollTabs(toward edge: HorizontalEdge) {
        let frames = frames
        let offset = scrollGeometry.offset
        let rightEdge = offset + scrollGeometry.viewportWidth
        let target: CGFloat
        switch edge {
        case .leading:
            let previous = tabs.reversed().compactMap { frames[$0.id] }.first { $0.minX < offset - 0.5 }
            target = max(0, (previous?.minX ?? 0) - tabPadding)
        case .trailing:
            let next = tabs.compactMap { frames[$0.id] }.first { $0.maxX > rightEdge + 0.5 }
            target = min(scrollGeometry.maxOffset,
                         next.map { $0.maxX + tabPadding - scrollGeometry.viewportWidth } ?? scrollGeometry.maxOffset)
        }
        withAnimation(animation) { scrollPosition.scrollTo(x: target) }
    }

    private func updateSlide(_ tab: OpenedDocument, value: DragGesture.Value) {
        guard let frame = dragFrames[tab.id] else { return }
        if sliding == nil {
            sliding = DocumentTabSlide(id: tab.id, origin: frame.minX, width: frame.width)
        }
        guard sliding?.id == tab.id else { return }
        dragPoint = value.location
        dragIntoWorkspace(tab.id, value.location, false)
        guard value.location.y < 44 else { return }
        sliding?.translation = value.translation.width
        guard let sliding,
              let destination = DocumentTabOrdering.destination(units.compactMap(\.first), frames: dragFrames,
                  moving: units.first(where: { $0.contains(tab.id) })!.first!, center: sliding.origin + sliding.translation + sliding.width / 2) else { return }
        reorder(tab.id, destination.id, destination.after)
    }

    private func endSlide() {
        if let sliding, let dragPoint { dragIntoWorkspace(sliding.id, dragPoint, true) }
        withAnimation(animation) { sliding = nil; dragPoint = nil }
    }

    private func move(_ tab: OpenedDocument, by delta: Int) {
        guard let index = units.firstIndex(where: { $0.contains(tab.id) }),
              units.indices.contains(index + delta), let target = units[index + delta].first else { return }
        reorder(tab.id, target, delta > 0)
    }
}

private struct DocumentTabScrollGeometry: Equatable {
    var offset: CGFloat = 0
    var viewportWidth: CGFloat = 0
    var contentWidth: CGFloat = 0

    var maxOffset: CGFloat { max(0, contentWidth - viewportWidth) }
}

private struct DocumentTabWidths: PreferenceKey {
    static let defaultValue: [UUID: CGFloat] = [:]
    static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

// Flat document navigation; elevation and lighting belong to the navigation rail.
private struct WorkspaceDocumentTab: View {
    let tab: OpenedDocument
    let selected: Bool
    let inSplit: Bool
    let selectionNamespace: Namespace.ID
    let animatesSelection: Bool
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
                        .italic(tab.isPreview)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .foregroundStyle(inSplit ? (selected ? colors.tabGroupText : colors.tabGroupSecondary) : selected ? colors.text : colors.secondary)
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
            .accessibilityValue([tab.isPreview ? "Preview" : "", inSplit ? "Visible in Split View" : "", tab.hasChanges ? "Unsaved changes" : ""].filter { !$0.isEmpty }.joined(separator: ", "))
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
            if selected {
                if animatesSelection {
                    selectionBackground
                        .matchedGeometryEffect(id: "documentSelection", in: selectionNamespace)
                } else {
                    selectionBackground
                }
            } else {
                RoundedRectangle(cornerRadius: 5)
                    .fill(colors.text.opacity(hovered ? (inSplit ? 0.035 : 0.025) : 0))
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onHover { hovered = $0 }
        .simultaneousGesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named("workspaceWindow"))
                .onChanged(slide)
                .onEnded { _ in endSlide() }
        )
    }

    private var selectionBackground: some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(colors.raised)
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(colors.text.opacity(scheme == .dark ? 0.17 : 0.14), lineWidth: 1)
            }
            .allowsHitTesting(false)
    }

}

