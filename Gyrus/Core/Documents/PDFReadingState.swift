import Foundation

nonisolated struct PDFReadingState: Codable, Equatable {
    static let zoomLevels = [50, 75, 100, 125, 150, 200, 300, 400]
    struct Viewport: Codable, Equatable {
        let page: Int
        let point: CGPoint
    }

    var page = 1
    var zoomPercent = 100
    var showsTwoPages = false
    var scrollsContinuously = true
    var showsSearch = false
    var searchQuery: String?
    var viewport: Viewport?
    var sidebar = ReaderSidebarLayout()
    var outlineDisclosure: [IndexPath: Bool] = [:]
    var markupStyles: [PDFTextMarkup: PDFMarkupStyle] = [:]
    // Optional storage keeps reading settings saved before bookmarks were added decodable.
    private var savedBookmarks: Set<Int>?
    var bookmarkedPages: Set<Int> {
        get { savedBookmarks ?? [] }
        set { savedBookmarks = newValue }
    }

    static func load(for url: URL) -> Self? {
        guard let data = UserDefaults.standard.data(forKey: key(for: url)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func store(for url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.key(for: url))
    }

    private static func key(for url: URL) -> String {
        "PDFReadingState." + url.standardizedFileURL.resolvingSymlinksInPath().absoluteString
    }
}
