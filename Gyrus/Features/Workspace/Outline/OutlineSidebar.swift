import AppKit
import PDFKit
import SwiftUI

struct OutlineEntry: Identifiable {
    let id: IndexPath
    let title: String
    let destination: PDFDestination?
    let pageNumber: Int?
    let initiallyExpanded: Bool
    var children: [OutlineEntry]

    var descendants: [OutlineEntry] { children.flatMap { [$0] + $0.descendants } }

    func matching(_ query: String) -> Self? {
        if title.localizedStandardContains(query) { return self }
        let matches = children.compactMap { $0.matching(query) }
        guard !matches.isEmpty else { return nil }
        var entry = self
        entry.children = matches
        return entry
    }

    static func children(of outline: PDFOutline, in document: PDFDocument, path: IndexPath = IndexPath()) -> [Self] {
        (0..<outline.numberOfChildren).compactMap { index in
            guard let child = outline.child(at: index) else { return nil }
            let id = path.appending(index)
            let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination
            let pageIndex = destination?.page.map { document.index(for: $0) }
            return Self(id: id, title: child.label ?? "Untitled", destination: destination,
                        pageNumber: pageIndex.flatMap { $0 == NSNotFound ? nil : $0 + 1 },
                        initiallyExpanded: child.isOpen, children: children(of: child, in: document, path: id))
        }
    }
}

struct OutlineSidebar: View {
    let document: PDFDocument
    let currentPage: Int
    @Binding var disclosure: [IndexPath: Bool]
    let navigate: (PDFDestination) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var selectedEntry: IndexPath?
    @State private var searchDisclosure: [IndexPath: Bool] = [:]
    @State private var showsPageNumbers = true
    @State private var wrapsTitles = true

    private var entries: [OutlineEntry] {
        document.outlineRoot.map { OutlineEntry.children(of: $0, in: document) } ?? []
    }

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let entries = entries
        let allEntries = entries.flatMap { [$0] + $0.descendants }
        let filtered = searchTerm.isEmpty ? entries : entries.compactMap { $0.matching(searchTerm) }
        let selected = activeEntry(in: allEntries)
        let parents = allEntries.filter { !$0.children.isEmpty }
        let allExpanded = !parents.isEmpty && parents.allSatisfy {
            disclosure[$0.id] ?? $0.initiallyExpanded
        }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Outline")
                    .font(.system(size: 14, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button {
                    for entry in parents { disclosure[entry.id] = !allExpanded }
                } label: {
                    Image(systemName: allExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(parents.isEmpty || !searchTerm.isEmpty)
                .accessibilityLabel(allExpanded ? "Collapse All Sections" : "Expand All Sections")
                .help(allExpanded ? "Collapse All Sections" : "Expand All Sections")

                Menu {
                    Toggle("Show Page Numbers", isOn: $showsPageNumbers)
                    Toggle("Wrap Titles", isOn: $wrapsTitles)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 26, height: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Outline Options")
                .help("Outline Options")
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 10)

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search outline", text: $query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search outline")
                    .focused($searchFocused)
                    .onExitCommand { query = "" }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Outline Search")
                }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background { WorkspaceSurface(kind: .field, radius: 8) }
            .overlay {
                if searchFocused {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(WorkspaceColors(dark: colorScheme == .dark).accent, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .disabled(entries.isEmpty)

            if filtered.isEmpty {
                Text(entries.isEmpty ? "No document outline" : "No matching headings")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered) { entry in
                            OutlineRow(entry: entry,
                                       disclosure: searchTerm.isEmpty ? $disclosure : $searchDisclosure,
                                       searching: !searchTerm.isEmpty, selected: selected,
                                       showsPageNumbers: showsPageNumbers, wrapsTitles: wrapsTitles,
                                       select: select)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background { SidebarScrollbarStyle() }
                }
                .accessibilityLabel("Outline headings")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Document outline")
        .onChange(of: searchTerm) { _, _ in searchDisclosure.removeAll() }
    }

    private func activeEntry(in entries: [OutlineEntry]) -> IndexPath? {
        if let selected = entries.first(where: { $0.id == selectedEntry }), selected.pageNumber == currentPage {
            return selected.id
        }
        // Follow page navigation when the reader moves away from the explicitly chosen heading.
        return entries.filter { ($0.pageNumber ?? Int.max) <= currentPage }
            .max {
                if $0.pageNumber != $1.pageNumber { return ($0.pageNumber ?? 0) < ($1.pageNumber ?? 0) }
                return $0.id.count < $1.id.count
            }?.id
    }

    private func select(_ entry: OutlineEntry) {
        guard let destination = entry.destination, destination.page != nil else { return }
        selectedEntry = entry.id
        navigate(destination)
    }

    private struct OutlineRow: View {
        let entry: OutlineEntry
        @Binding var disclosure: [IndexPath: Bool]
        let searching: Bool
        let selected: IndexPath?
        let showsPageNumbers: Bool
        let wrapsTitles: Bool
        let select: (OutlineEntry) -> Void
        @Environment(\.colorScheme) private var colorScheme

        private var isExpanded: Bool { disclosure[entry.id] ?? (searching || entry.initiallyExpanded) }
        private var isSelected: Bool { selected == entry.id }

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    if !entry.children.isEmpty {
                        Button { disclosure[entry.id] = !isExpanded } label: {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 16, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isExpanded ? "Collapse \(entry.title)" : "Expand \(entry.title)")
                    } else {
                        Color.clear.frame(width: 16, height: 24).accessibilityHidden(true)
                    }
                    Button {
                        if entry.destination?.page != nil {
                            select(entry)
                        } else if !entry.children.isEmpty {
                            disclosure[entry.id] = !isExpanded
                        }
                    } label: {
                        HStack(alignment: .center, spacing: 8) {
                            Text(entry.title)
                                .font(.system(size: 12, weight: isSelected || (entry.id.count == 1 && !entry.children.isEmpty) ? .semibold : .regular))
                                .multilineTextAlignment(.leading)
                                .lineLimit(wrapsTitles ? nil : 1)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if showsPageNumbers, let page = entry.pageNumber {
                                Text("\(page)")
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                                    .frame(minWidth: 20, alignment: .trailing)
                            }
                        }
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(entry.destination?.page == nil && entry.children.isEmpty)
                    .accessibilityLabel(entry.title)
                    .accessibilityValue(entry.pageNumber.map { "Page \($0)" } ?? "")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .help(entry.title)
                }
                .padding(.leading, 5 + CGFloat(min(entry.id.count - 1, 8)) * 18)
                .padding(.trailing, 9)
                .background {
                    if isSelected {
                        WorkspaceSurface()
                    }
                }
                .padding(.top, entry.id.count == 1 && entry.id.last != 0 ? 10 : 0)
                if isExpanded {
                    ForEach(entry.children) { child in
                        OutlineRow(entry: child, disclosure: $disclosure, searching: searching, selected: selected,
                                   showsPageNumbers: showsPageNumbers, wrapsTitles: wrapsTitles, select: select)
                    }
                }
            }
        }
    }
}
