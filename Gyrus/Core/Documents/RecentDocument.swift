import AppKit
import PDFKit
import SwiftUI

nonisolated struct RecentDocument: Codable, Equatable, Identifiable, Sendable {
    let url: URL
    private let bookmark: Data?

    var id: URL { url }
    var filename: String { url.lastPathComponent }

    init(url: URL) {
        self.url = url.standardizedFileURL
        bookmark = (try? url.bookmarkData(options: .withSecurityScope)) ??
            (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]))
    }

    nonisolated func resolveURL() throws -> URL {
        guard let bookmark else { return url }
        var isStale = false
        return try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                       relativeTo: nil, bookmarkDataIsStale: &isStale)
    }

    nonisolated func previewData() -> Data? {
        guard let url = try? resolveURL() else { return nil }
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

        if ImageDocumentIO.isImage(url) || ImageDocumentIO.isPackage(url) { return ImageDocumentIO.preview(url) }
        guard let document = PDFDocument(url: url), !document.isLocked,
              let page = document.page(at: 0) else { return nil }
        return page.thumbnail(of: CGSize(width: 224, height: 272), for: .cropBox).tiffRepresentation
    }
}

