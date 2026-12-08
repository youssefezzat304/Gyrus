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
    @Environment(\.colorScheme) private var scheme
    private var colors: WorkspaceColors { WorkspaceColors(dark: scheme == .dark) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: openFile) { Label("Open File", systemImage: "folder") }
                    .buttonStyle(WorkspaceActionButtonStyle(role: .primary))
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 48)

            VStack(spacing: 12) {
                recentGallery.frame(maxHeight: .infinity)
                HomeConverter()
                    .modifier(WorkspacePanel())
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .background(colors.shell)
    }

    private var recentGallery: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Recent Files", systemImage: "clock")
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)
                .padding(.top, 16)
            if recentFiles.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text").font(.system(size: 28, weight: .regular))
                        .foregroundStyle(colors.secondary).accessibilityHidden(true)
                    Text("No Recent Files").font(.system(size: 14, weight: .medium))
                    Text("PDFs you open will appear here.")
                        .font(.system(size: 13)).foregroundStyle(colors.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 200), spacing: 12)], spacing: 16) {
                        ForEach(recentFiles) { file in
                            RecentPDFTile(file: file, open: { openRecent(file) })
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Recent documents")
            }
        }
        .modifier(WorkspacePanel())
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

private struct RecentPDFTile: View {
    let file: RecentPDF
    let open: () -> Void
    @State private var preview: NSImage?
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    private var colors: WorkspaceColors { WorkspaceColors(dark: scheme == .dark) }

    var body: some View {
        Button(action: open) {
            VStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 6).fill(.white)
                    if let preview {
                        Image(nsImage: preview).resizable().scaledToFit()
                            .frame(width: 110, height: 132, alignment: .top)
                    } else {
                        Image(systemName: "doc.text").font(.system(size: 28, weight: .regular))
                            .foregroundStyle(Color.gray)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Text("PDF")
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .foregroundStyle(colors.secondary)
                        .background(colors.field, in: RoundedRectangle(cornerRadius: 4))
                        .padding(5)
                }
                .frame(width: 110, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
                Text(file.filename).font(.system(size: 13))
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(colors.text.opacity(hovered ? 0.04 : 0), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(colors.accent, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .accessibilityLabel(file.filename)
        .help("\(file.filename)\n\(file.url.path)")
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .task(id: file.id) {
            let recent = file
            let data = await Task.detached(priority: .utility) { recent.previewData() }.value
            guard !Task.isCancelled, let data else { return }
            preview = NSImage(data: data)
        }
    }
}
