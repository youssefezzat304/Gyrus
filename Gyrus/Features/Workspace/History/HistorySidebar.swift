import SwiftUI

struct HistorySidebar: View {
    let tab: OpenedDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("History").font(.headline)
                Spacer()
                ReaderButton("Clear History", symbol: "trash", action: tab.canModify && !tab.history.entries.isEmpty ? { tab.clearHistory() } : nil)
                    .help("Clear History")
            }
            .padding(12)
            WorkspaceDivider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(tab.history.entries.indices.reversed(), id: \.self) { index in
                        let entry = tab.history.entries[index]
                        row(title: entry.title, date: entry.timestamp, pages: entry.pages,
                            revision: entry.revisionID, position: index + 1)
                    }
                    row(title: "Starting Revision", date: tab.history.baselineDate, pages: [], revision: tab.history.baselineID, position: 0)
                }
                .padding(8)
            }
            .background { SidebarScrollbarStyle() }
        }
        .accessibilityLabel("Document History")
    }

    private func row(title: String, date: Date, pages: [Int], revision: UUID, position: Int) -> some View {
        let current = revision == tab.currentRevisionID
        let saved = revision == tab.savedRevisionID
        let available = tab.canModify && tab.history.canRestore(to: position)
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(title).font(.callout.weight(current ? .semibold : .regular))
                    if saved {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .help("Saved revision")
                            .accessibilityLabel("Saved revision")
                    }
                }
                Text(date, format: .dateTime.month(.abbreviated).day().hour().minute().second()).font(.caption).foregroundStyle(.secondary)
                if !pages.isEmpty {
                    Text(pages.count == 1 ? "Page \(pages[0])" : "Pages \(pages.map(String.init).joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if !current && !available && tab.canModify { Text("Unavailable").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if current {
                Image(systemName: tab.integrityBlocked ? "exclamationmark.triangle.fill" : "circle.inset.filled")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .help(tab.integrityBlocked ? "Last verified revision" : "Current revision")
                    .accessibilityLabel(tab.integrityBlocked ? "Last verified revision" : "Current revision")
            } else {
                ReaderButton("Restore \(title)", symbol: "arrow.uturn.backward",
                             action: available ? { tab.restoreRevision(revision) } : nil)
                    .help("Restore revision")
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(current ? Color.accentColor.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }
}
