import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FolderNavigation {
    private(set) var directory: URL?
    private var backHistory: [URL] = []
    private var forwardHistory: [URL] = []
    var expandedFolders: Set<URL> = []
    var selectedFolder: URL?

    var canGoBack: Bool { !backHistory.isEmpty }
    var canGoForward: Bool { !forwardHistory.isEmpty }

    mutating func visit(_ destination: URL, from current: URL) {
        guard destination != current else { return }
        backHistory.append(current)
        forwardHistory.removeAll()
        directory = destination
        selectedFolder = nil
    }

    mutating func goBack(from current: URL) {
        guard let previous = backHistory.popLast() else { return }
        forwardHistory.append(current)
        directory = previous
        selectedFolder = nil
    }

    mutating func goForward(from current: URL) {
        guard let next = forwardHistory.popLast() else { return }
        backHistory.append(current)
        directory = next
        selectedFolder = nil
    }
}

@Observable
final class FolderAccess {
    private(set) var revision = 0
    private var grants: [URL: Grant] = [:]

    func chooseFolder(at directory: URL, onChoice: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.directoryURL = directory
        panel.prompt = "Choose Folder"
        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            let directory = url.standardizedFileURL
            self.grants[directory] = Grant(url: url)
            self.revision += 1
            onChoice(directory)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: complete)
        } else {
            panel.begin(completionHandler: complete)
        }
    }

    private final class Grant {
        let url: URL

        init(url: URL) { self.url = url }

        deinit {
            // NSOpenPanel starts security-scoped access for the selected folder.
            url.stopAccessingSecurityScopedResource()
        }
    }
}

struct FileBrowserSidebar: View {
    private enum Section: String, CaseIterable { case folders = "Folders", favorites = "Favorites" }

    let documentURL: URL
    @Binding var navigation: FolderNavigation
    let folderAccess: FolderAccess
    let favorites: FavoriteFolders
    let openDocumentURLs: [URL]
    let recentFolders: [URL]
    let recordFolderVisit: (URL) -> Void
    let isSplit: Bool
    let toggleSplit: () -> Void
    let openFile: (URL, Bool) -> Void
    @Environment(\.colorScheme) private var colorScheme
    private var colors: WorkspaceColors { WorkspaceColors(dark: colorScheme == .dark) }
    @State private var section = Section.folders
    @State private var collapsedRoots: Set<URL> = []
    @State private var showsOpenFolders = false
    @State private var showsRecentFolders = false

    private var documentFolder: URL { documentURL.deletingLastPathComponent().standardizedFileURL }
    private var directory: URL { navigation.directory ?? documentFolder }
    private var selectedFolder: URL { navigation.selectedFolder ?? directory }

    var body: some View {
        let counts = FolderOpenFileCounts(openDocumentURLs: openDocumentURLs)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Section.allCases, id: \.self) { item in
                    Button { section = item } label: {
                        Text(item.rawValue)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(section == item ? colors.text : colors.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background {
                                if section == item {
                                    RoundedRectangle(cornerRadius: 7)
                                        .fill(colors.raised)
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 7)
                                                .strokeBorder(colors.edge, lineWidth: 1)
                                        }
                                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 2, y: 1)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(section == item ? .isSelected : [])
                }
            }
            .padding(3)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(colors.field)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(colors.edge, lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.20 : 0.04), radius: 2, y: -1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Folder browser")
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 6)
            navigationControls
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if section == .folders {
                        folderShortcuts("Open Folders", folders: counts.folders, counts: counts, expanded: $showsOpenFolders)
                        folderShortcuts("Recent", folders: recentFolders, counts: counts, expanded: $showsRecentFolders)
                        WorkspaceDivider()
                        folderTree(directory, counts: counts)
                            .id(directory)
                    } else if favorites.folders.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No favorite folders").font(.callout)
                            Text("Use the star or a folder’s context menu to add a favorite.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(8)
                    } else {
                        ForEach(favorites.folders, id: \.self) { root in
                            folderTree(root, counts: counts)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { SidebarScrollbarStyle() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files")
        .onChange(of: directory) { _, _ in
            navigation.selectedFolder = nil
            collapsedRoots.remove(directory)
        }
    }

    private func folderShortcuts(_ title: String, folders: [URL], counts: FolderOpenFileCounts, expanded: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            FolderSectionHeader(title: title, expanded: expanded)
            VStack(spacing: 0) {
                if expanded.wrappedValue {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(folders, id: \.self) { folder in
                            FolderTreeRow(name: folderName(folder), symbol: "folder", count: counts[folder],
                                          selected: directory == folder, isFolder: true, expanded: false,
                                          unavailable: false, isCurrentDocument: false, select: { visit(folder) })
                                .contextMenu { favoriteAction(folder) }
                                .help(folder.path)
                        }
                        if folders.isEmpty {
                            Text("No folders")
                                .font(.caption)
                                .foregroundStyle(colors.secondary)
                                .padding(.leading, 22)
                                .padding(.bottom, 6)
                        }
                    }
                    .transition(.offset(y: -8).combined(with: .opacity))
                }
            }
            .clipped()
        }
    }

    private func folderTree(_ root: URL, counts: FolderOpenFileCounts) -> some View {
        let expanded = !collapsedRoots.contains(root) && (root == directory || navigation.expandedFolders.contains(root))
        return VStack(alignment: .leading, spacing: 1) {
            FolderTreeRow(name: folderName(root), symbol: expanded ? "folder.fill" : "folder", count: counts[root],
                          selected: selectedFolder == root, isFolder: true, expanded: expanded,
                          unavailable: false, isCurrentDocument: false,
                          select: { navigation.selectedFolder = root }, open: { visit(root) },
                          toggle: {
                              if expanded {
                                  collapsedRoots.insert(root)
                              } else {
                                  collapsedRoots.remove(root)
                                  navigation.expandedFolders.insert(root)
                              }
                          })
                .contextMenu { favoriteAction(root) }
                .help(root.path)
            if expanded {
                FolderListing(directory: root, depth: 0, revision: folderAccess.revision,
                              currentDocument: documentURL, counts: counts, favorites: favorites,
                              expandedFolders: $navigation.expandedFolders, selectedFolder: $navigation.selectedFolder,
                              visit: visit, openFile: openFile, requestAccess: chooseFolder)
                    .padding(.leading, 14)
            }
        }
    }

    private func folderName(_ url: URL) -> String {
        url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }

    private var navigationControls: some View {
        let parent = directory.deletingLastPathComponent().standardizedFileURL
        return HStack(spacing: 1) {
            ReaderButton("Back", symbol: "chevron.left", action: navigation.canGoBack ? {
                navigation.goBack(from: directory)
                recordFolderVisit(directory)
            } : nil).help("Back")
            ReaderButton("Forward", symbol: "chevron.right", action: navigation.canGoForward ? {
                navigation.goForward(from: directory)
                recordFolderVisit(directory)
            } : nil).help("Forward")
            ReaderButton("Parent Folder", symbol: "arrow.up", action: parent != directory ? { visit(parent) } : nil)
                .help("Parent Folder")
            Spacer(minLength: 0)
            ReaderButton(favorites.contains(selectedFolder) ? "Remove Favorite" : "Add Favorite",
                         symbol: favorites.contains(selectedFolder) ? "star.fill" : "star") {
                favorites.toggle(selectedFolder)
            }.help(favorites.contains(selectedFolder) ? "Remove Favorite" : "Add Favorite")
            ReaderButton("Choose Folder…", symbol: "folder.badge.plus") { chooseFolder(directory) }
                .help("Choose Folder…")
            ReaderButton(isSplit ? "Unsplit Sidebar" : "Split Sidebar", symbol: "rectangle.split.1x2",
                         isSelected: isSplit, action: toggleSplit)
                .help(isSplit ? "Unsplit Sidebar" : "Split Sidebar")
        }
        .padding(.horizontal, 7)
        .padding(.bottom, 6)
    }

    private func favoriteAction(_ url: URL) -> some View {
        Button(favorites.contains(url) ? "Remove from Favorites" : "Add to Favorites",
               systemImage: favorites.contains(url) ? "star.slash" : "star") { favorites.toggle(url) }
    }

    private func visit(_ url: URL) {
        navigation.visit(url, from: directory)
        collapsedRoots.remove(url)
        recordFolderVisit(url)
        section = .folders
    }

    private func chooseFolder(_ start: URL) {
        folderAccess.chooseFolder(at: start) {
            favorites.refreshBookmark(for: $0)
            visit($0)
        }
    }
}

private struct FolderSectionHeader: View {
    let title: String
    @Binding var expanded: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        let colors = WorkspaceColors(dark: colorScheme == .dark)
        VStack(spacing: 0) {
            WorkspaceDivider()
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 11)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(hovered || expanded ? colors.text : colors.secondary)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .modifier(WorkspaceFocus(focused: focused))
            .onHover { hovered = $0 }
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        }
    }
}

private struct FolderTreeRow: View {
    let name: String
    let symbol: String
    let count: Int
    let selected: Bool
    let isFolder: Bool
    let expanded: Bool
    let unavailable: Bool
    let isCurrentDocument: Bool
    let select: () -> Void
    var open: (() -> Void)? = nil
    var toggle: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 3) {
            if isFolder, let toggle {
                Button(action: toggle) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 11, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Collapse \(name)" : "Expand \(name)")
            } else {
                Color.clear.frame(width: 11).accessibilityHidden(true)
            }
            Button(action: select) {
                HStack(spacing: 7) {
                    Image(systemName: symbol)
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(width: 15)
                        .accessibilityHidden(true)
                    Text(name)
                        .font(.system(size: 12, weight: selected || isCurrentDocument ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isFolder && count > 0 {
                        Text("\(count)")
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                .foregroundStyle(unavailable ? .tertiary : .primary)
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture(count: 2).onEnded { open?() })
            .disabled(unavailable)
            .accessibilityLabel(name)
            .accessibilityValue(isFolder ? "\(count) open files" : "")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction(named: Text("Open"), open ?? select)
            .help(isFolder && open != nil ? "\(name) · \(count) open files · Double-click to open" : name)
        }
        .padding(.horizontal, 4)
        .background {
            if selected {
                WorkspaceSurface()
            }
        }
    }
}

private struct FolderListing: View {
    let directory: URL
    let depth: Int
    let revision: Int
    let currentDocument: URL
    let counts: FolderOpenFileCounts
    let favorites: FavoriteFolders
    @Binding var expandedFolders: Set<URL>
    @Binding var selectedFolder: URL?
    let visit: (URL) -> Void
    let openFile: (URL, Bool) -> Void
    let requestAccess: (URL) -> Void
    @State private var listing: Result<[FolderEntry], Error>?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            switch listing {
            case .success(let entries) where !entries.isEmpty:
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 1) {
                        row(entry)
                        if expandedFolders.contains(entry.url), entry.kind == .folder {
                            FolderListing(directory: entry.url, depth: depth + 1, revision: revision,
                                          currentDocument: currentDocument, counts: counts, favorites: favorites,
                                          expandedFolders: $expandedFolders, selectedFolder: $selectedFolder,
                                          visit: visit, openFile: openFile, requestAccess: requestAccess)
                                .padding(.leading, depth < 8 ? 18 : 0)
                        }
                    }
                    .padding(.leading, 13)
                    .background(alignment: .leading) {
                        FolderBranchGuide(last: entry.id == entries.last?.id)
                            .stroke(.primary.opacity(0.08), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                            .frame(width: 12)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            case .success:
                Text("This folder is empty.").font(.caption).foregroundStyle(.secondary).padding(8)
            case .failure:
                VStack(alignment: .leading, spacing: 6) {
                    Text("This folder couldn’t be read.").font(.callout).foregroundStyle(.secondary)
                    Button("Allow Folder Access…") { requestAccess(directory) }.controlSize(.small)
                }.padding(8)
            case nil:
                ProgressView().controlSize(.small).padding(8).accessibilityLabel("Loading folder")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: revision) {
            do {
                let entries = try await FolderEntry.read(directory)
                guard !Task.isCancelled else { return }
                listing = .success(entries)
            } catch {
                guard !Task.isCancelled else { return }
                listing = .failure(error)
            }
        }
    }

    private func row(_ entry: FolderEntry) -> some View {
        let expanded = expandedFolders.contains(entry.url)
        return FolderTreeRow(name: entry.name, symbol: entry.kind == .folder && expanded ? "folder.fill" : entry.kind.symbol,
                             count: counts[entry.url], selected: selectedFolder == entry.url,
                             isFolder: entry.kind == .folder, expanded: expanded, unavailable: entry.kind == .unavailable,
                             isCurrentDocument: currentDocument == entry.url,
                             select: {
                                 switch entry.kind {
                                 case .folder: selectedFolder = entry.url
                                 case .pdf, .image:
                                     selectedFolder = nil
                                     openFile(entry.url, true)
                                 case .unavailable: break
                                 }
                             }, open: {
                                 switch entry.kind {
                                 case .folder: visit(entry.url)
                                 case .pdf, .image: openFile(entry.url, false)
                                 case .unavailable: break
                                 }
                             }, toggle: {
                                 if expanded { expandedFolders.remove(entry.url) } else { expandedFolders.insert(entry.url) }
                             })
            .contextMenu {
                if entry.kind == .folder {
                    Button(favorites.contains(entry.url) ? "Remove from Favorites" : "Add to Favorites",
                           systemImage: favorites.contains(entry.url) ? "star.slash" : "star") { favorites.toggle(entry.url) }
                }
            }
    }
}

private struct FolderBranchGuide: Shape {
    let last: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let middle: CGFloat = 14
        path.move(to: CGPoint(x: 4, y: 0))
        path.addLine(to: CGPoint(x: 4, y: middle - 4))
        path.addQuadCurve(to: CGPoint(x: 8, y: middle), control: CGPoint(x: 4, y: middle))
        path.addLine(to: CGPoint(x: rect.maxX, y: middle))
        if !last {
            path.move(to: CGPoint(x: 4, y: middle - 4))
            path.addLine(to: CGPoint(x: 4, y: rect.maxY))
        }
        return path
    }
}
private nonisolated struct FolderEntry: Identifiable, Sendable {
    enum Kind: Sendable {
        case folder
        case pdf
        case image
        case unavailable

        var symbol: String {
            switch self {
            case .folder: "folder"
            case .pdf: "doc.richtext"
            case .image: "photo"
            case .unavailable: "doc"
            }
        }
    }

    let url: URL
    let name: String
    let kind: Kind

    var id: URL { url }

    @concurrent
    static func read(_ directory: URL) async throws -> [Self] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isRegularFileKey,
                                        .isReadableKey, .contentTypeKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                               options: .skipsHiddenFiles)
        return try urls.map { url in
            try Task.checkCancellation()
            let values = try? url.resourceValues(forKeys: keys)
            let kind: Kind
            if ImageDocumentIO.supports(url), values?.isReadable != false {
                kind = ImageDocumentIO.isImage(url) || ImageDocumentIO.isPackage(url) ? .image : .pdf
            } else if values?.isDirectory == true, values?.isPackage != true {
                kind = .folder
            } else if values?.isRegularFile == true, values?.isReadable != false,
                      values?.contentType?.conforms(to: .pdf) == true ||
                      UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true {
                kind = .pdf
            } else {
                kind = .unavailable
            }
            return Self(url: url.standardizedFileURL, name: url.lastPathComponent, kind: kind)
        }
        .sorted { first, second in
            let firstIsFolder = first.kind == .folder
            let secondIsFolder = second.kind == .folder
            if firstIsFolder != secondIsFolder { return firstIsFolder }
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.name < second.name : order == .orderedAscending
        }
    }
}
