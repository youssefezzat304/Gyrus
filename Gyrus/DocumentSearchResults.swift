import SwiftUI

@Observable
final class DocumentSearch {
    private(set) var matches: [PDFSearchMatch] = []
    private(set) var selectedMatch: PDFSearchMatch?
    private(set) var isSearching = false
    private(set) var indexedPages = 0
    private(set) var unreadablePages = 0
    private(set) var failed = false
    private var lastQuery = ""

    var selectedIndex: Int? {
        guard let selectedMatch else { return nil }
        return matches.firstIndex { $0.id == selectedMatch.id }
    }

    func run(query: String, on index: PDFSearchIndex, pageCount: Int) async {
        if query != lastQuery {
            matches = []
            selectedMatch = nil
            indexedPages = 0
            unreadablePages = 0
            lastQuery = query
        }
        failed = false
        isSearching = !query.isEmpty
        guard isSearching else { return }

        do {
            try await Task.sleep(for: .milliseconds(180))
            let cached = try await index.cachedMatches(for: query)
            try Task.checkCancellation()
            matches = cached.matches
            updateProgress(cached)
            while indexedPages < pageCount, let batch = try await index.indexNextPage(for: query) {
                try Task.checkCancellation()
                if !batch.matches.isEmpty {
                    matches.append(contentsOf: batch.matches)
                }
                updateProgress(batch)
            }
            isSearching = false
        } catch {
            guard !Task.isCancelled else { return }
            failed = true
            isSearching = false
        }
    }

    func select(_ match: PDFSearchMatch) {
        selectedMatch = match
    }

    func adjacent(by offset: Int) -> PDFSearchMatch? {
        guard !matches.isEmpty else { return nil }
        guard let selectedIndex else { return offset > 0 ? matches.first : matches.last }
        return matches[(selectedIndex + offset + matches.count) % matches.count]
    }

    private func updateProgress(_ batch: PDFSearchIndex.Batch) {
        indexedPages = batch.indexedPages
        unreadablePages = batch.unreadablePages
    }
}

struct DocumentSearchResults: View {
    let query: String
    let search: DocumentSearch
    let pageCount: Int
    let select: (PDFSearchMatch) -> Void
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { WorkspaceColors(dark: scheme == .dark).accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            WorkspaceDivider()

            if !query.isEmpty && search.isSearching {
                ProgressView(value: Double(search.indexedPages), total: Double(pageCount))
                    .controlSize(.small)
                    .accessibilityLabel("Document search progress")
                Text("Searching \(search.indexedPages) of \(pageCount) pages")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if search.failed {
                Text("This PDF could not be searched.")
                    .foregroundStyle(.secondary)
            } else if query.isEmpty {
                Text("Enter a word or phrase to search this PDF.")
                    .foregroundStyle(.secondary)
            } else if search.matches.isEmpty && !search.isSearching {
                Text("No matches found.")
                    .foregroundStyle(.secondary)
            } else if !search.matches.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(search.matches) { match in
                                result(match)
                            }
                        }
                    }
                    .accessibilityLabel("Search matches")
                    .onChange(of: search.selectedMatch?.id) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }

            if !query.isEmpty && !search.isSearching && search.unreadablePages > 0 {
                Text("\(search.unreadablePages) pages could not be read.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Document search results")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Search Results")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 4) {
                Group {
                    if let index = search.selectedIndex {
                        Text("\(index + 1) of \(search.matches.count)")
                    } else if search.matches.count == 1 {
                        Text("1 match")
                    } else {
                        Text("\(search.matches.count) matches")
                    }
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)

                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    ReaderButton("Previous Match", symbol: "chevron.up") {
                        if let match = search.adjacent(by: -1) { select(match) }
                    }
                    ReaderButton("Next Match", symbol: "chevron.down") {
                        if let match = search.adjacent(by: 1) { select(match) }
                    }
                }
                .disabled(search.matches.isEmpty)
            }
        }
        .padding(.horizontal, 4)
    }

    private func result(_ match: PDFSearchMatch) -> some View {
        let isSelected = search.selectedMatch?.id == match.id

        return Button {
            select(match)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("Page \(match.pageIndex + 1)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(highlightedSnippet(match.snippet))
                    .font(.callout)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(ReaderButtonStyle(isSelected: isSelected, selectionColor: accent))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func highlightedSnippet(_ snippet: PDFSearchMatch.Snippet) -> AttributedString {
        var match = AttributedString(snippet.match)
        match.backgroundColor = accent.opacity(0.26)
        match.font = .callout.weight(.semibold)
        return AttributedString(snippet.leading) + match + AttributedString(snippet.trailing)
    }
}
