import AppKit

@Observable
final class FavoriteFolders {
    private struct Record: Codable {
        let url: URL
        let bookmark: Data?
    }

    private(set) var folders: [URL] = []
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var records: [Record] = []
    @ObservationIgnored private var accessed: [URL: URL] = [:]
    private static let key = "favoriteFolders"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
        for record in saved {
            var stale = false
            let resolved = record.bookmark.flatMap {
                try? URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI],
                         relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            let resource = resolved ?? record.url
            let url = resource.standardizedFileURL
            guard !folders.contains(url) else { continue }
            if resource.startAccessingSecurityScopedResource() { accessed[url] = resource }
            let bookmark = stale ? Self.bookmark(for: resource) : record.bookmark
            records.append(Record(url: url, bookmark: bookmark))
            folders.append(url)
        }
        save()
    }

    deinit {
        for url in accessed.values { url.stopAccessingSecurityScopedResource() }
    }

    func contains(_ url: URL) -> Bool { folders.contains(url.standardizedFileURL) }

    func toggle(_ resource: URL) {
        let url = resource.standardizedFileURL
        if let index = folders.firstIndex(of: url) {
            folders.remove(at: index)
            records.removeAll { $0.url == url }
            if let resource = accessed.removeValue(forKey: url) { resource.stopAccessingSecurityScopedResource() }
        } else {
            if resource.startAccessingSecurityScopedResource() { accessed[url] = resource }
            folders.append(url)
            records.append(Record(url: url, bookmark: Self.bookmark(for: resource)))
        }
        save()
    }

    func refreshBookmark(for url: URL) {
        guard let index = records.firstIndex(where: { $0.url == url.standardizedFileURL }),
              let bookmark = Self.bookmark(for: url) else { return }
        records[index] = Record(url: url.standardizedFileURL, bookmark: bookmark)
        save()
    }

    private static func bookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: Self.key) }
    }
}

struct FolderOpenFileCounts {
    private var counts: [URL: Int] = [:]
    private(set) var folders: [URL] = []

    init(openDocumentURLs: [URL]) {
        var seenFiles: Set<URL> = []
        for url in openDocumentURLs.map(\.standardizedFileURL) where seenFiles.insert(url).inserted {
            let folder = url.deletingLastPathComponent()
            if counts[folder] == nil { folders.append(folder) }
            counts[folder, default: 0] += 1
        }
    }

    subscript(folder: URL) -> Int { counts[folder.standardizedFileURL, default: 0] }
}
