import AppKit
import PDFKit
import SwiftUI

struct RecentPDF: Codable, Equatable, Identifiable, Sendable {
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

        guard let document = PDFDocument(url: url), !document.isLocked,
              let page = document.page(at: 0) else { return nil }
        return page.thumbnail(of: CGSize(width: 224, height: 272), for: .cropBox).tiffRepresentation
    }
}

struct HomeView: View {
    let recentFiles: [RecentPDF]
    let openFile: () -> Void
    let openRecent: (RecentPDF) -> Void

    @Environment(\.colorScheme) private var colorScheme
    private let filesPerShelf = 5

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: openFile) {
                    Label("Open File", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 6))
                .controlSize(.large)
                .tint(HomeStyle.accent)
                Spacer()
            }
            .padding(.horizontal, 22)
            .frame(height: 58)

            Divider()

            VStack(spacing: 10) {
                recentGallery
                    .frame(maxHeight: .infinity)
                Divider()
                HomeConverter()
                    .homePanel()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(colorScheme == .dark ? Color(red: 0.095, green: 0.10, blue: 0.11) :
                        Color(nsColor: .windowBackgroundColor))
    }

    private var recentGallery: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Recent Files", systemImage: "clock")
                .font(.system(size: 19, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 18)
                .padding(.top, 10)

            if recentFiles.isEmpty {
                ContentUnavailableView("No Recent Files", systemImage: "clock",
                                       description: Text("PDFs you open will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(stride(from: 0, to: recentFiles.count, by: filesPerShelf)),
                                id: \.self) { start in
                            if start > 0 { Divider() }
                            shelf(startingAt: start)
                        }
                    }
                    .padding(.horizontal, 15)
                }
            }
        }
        .homePanel()
    }

    private func shelf(startingAt start: Int) -> some View {
        let files = recentFiles[start..<min(start + filesPerShelf, recentFiles.count)]

        return HStack(spacing: 8) {
            ForEach(files) { file in
                RecentPDFTile(file: file, open: { openRecent(file) })
                    .frame(maxWidth: .infinity)
            }

            ForEach(0..<(filesPerShelf - files.count), id: \.self) { _ in
                Color.clear
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 10)
    }
}

private struct RecentPDFTile: View {
    let file: RecentPDF
    let open: () -> Void
    @State private var preview: NSImage?
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(.white)
                    if let preview {
                        Image(nsImage: preview)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 110, height: 132, alignment: .top)
                    } else {
                        Image(systemName: "doc.text")
                            .font(.system(size: 38, weight: .light))
                            .foregroundStyle(HomeStyle.accent)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Text("PDF")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .foregroundStyle(.white)
                        .background(Color(red: 0.59, green: 0.14, blue: 0.15), in: RoundedRectangle(cornerRadius: 3))
                        .padding(5)
                }
                .frame(width: 110, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)

                Text(file.filename)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(5)
            .frame(maxWidth: .infinity)
            .background(isHovered ? Color.primary.opacity(0.06) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(file.filename)
        .onHover { isHovered = $0 }
        .task(id: file.id) {
            let recent = file
            let data = await Task.detached(priority: .utility) { recent.previewData() }.value
            guard !Task.isCancelled, let data else { return }
            preview = NSImage(data: data)
        }
    }
}

enum HomeStyle {
    static let accent = Color(red: 0.10, green: 0.46, blue: 0.41)
}

private struct HomePanel: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(colorScheme == .dark ? Color(red: 0.128, green: 0.135, blue: 0.145) :
                            Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(.primary.opacity(0.16))
                    .allowsHitTesting(false)
            }
    }
}

private extension View {
    func homePanel() -> some View { modifier(HomePanel()) }
}
