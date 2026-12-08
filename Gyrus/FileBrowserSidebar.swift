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
    let documentURL: URL
    @Binding var navigation: FolderNavigation
    let folderAccess: FolderAccess
    let isSplit: Bool
    let toggleSplit: () -> Void
    let openFile: (URL) -> Void

    private var documentFolder: URL { documentURL.deletingLastPathComponent() }
    private var directory: URL { navigation.directory ?? documentFolder }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                FolderListing(directory: directory, depth: 0, revision: folderAccess.revision,
                              currentDocument: documentURL, expandedFolders: $navigation.expandedFolders,
                              selectedFolder: $navigation.selectedFolder,
                              visit: { navigation.visit($0, from: directory) }, openFile: openFile,
                              requestAccess: chooseFolder)
                    .padding(6)
                    .background { SidebarScrollbarStyle() }
            }
            .id(directory)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files")
        .onChange(of: directory) { _, _ in navigation.selectedFolder = nil }
    }

    private var header: some View {
        let current = directory
        let parent = current.deletingLastPathComponent().standardizedFileURL
        let name = current.lastPathComponent.isEmpty ? current.path : current.lastPathComponent
        let splitTitle = isSplit ? "Unsplit Sidebar" : "Split Sidebar"

        return VStack(spacing: 2) {
            HStack(spacing: 0) {
                ReaderButton("Back", symbol: "chevron.left", action: navigation.canGoBack ? {
                    navigation.goBack(from: current)
                } : nil)
                .help("Back")
                ReaderButton("Forward", symbol: "chevron.right", action: navigation.canGoForward ? {
                    navigation.goForward(from: current)
                } : nil)
                .help("Forward")
                ReaderButton("Parent Folder", symbol: "arrow.up", action: parent != current ? {
                    navigation.visit(parent, from: current)
                } : nil)
                .help("Parent Folder")
                Spacer(minLength: 0)
                ReaderButton("Choose Folder…", symbol: "folder.badge.plus") { chooseFolder(current) }
                    .help("Choose Folder…")
            }
            HStack(spacing: 4) {
                Label(name, systemImage: "folder")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .help(current.path)
                ReaderButton(splitTitle, symbol: "rectangle.split.1x2", isSelected: isSplit, action: toggleSplit)
                    .help(splitTitle)
            }
            .padding(.leading, 4)
        }
        .padding(6)
    }

    private func chooseFolder(_ start: URL) {
        let current = directory
        folderAccess.chooseFolder(at: start) { navigation.visit($0, from: current) }
    }
}

private struct FolderListing: View {
    let directory: URL
    let depth: Int
    let revision: Int
    let currentDocument: URL
    @Binding var expandedFolders: Set<URL>
    @Binding var selectedFolder: URL?
    let visit: (URL) -> Void
    let openFile: (URL) -> Void
    let requestAccess: (URL) -> Void
    @State private var listing: Result<[FolderEntry], Error>?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            switch listing {
            case .success(let entries) where !entries.isEmpty:
                ForEach(entries) { entry in
                    row(entry)
                    if expandedFolders.contains(entry.url), entry.kind == .folder {
                        FolderListing(directory: entry.url, depth: depth + 1, revision: revision,
                                      currentDocument: currentDocument, expandedFolders: $expandedFolders,
                                      selectedFolder: $selectedFolder,
                                      visit: visit, openFile: openFile, requestAccess: requestAccess)
                    }
                }
            case .success:
                Text("This folder is empty.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(6)
            case .failure:
                VStack(alignment: .leading, spacing: 6) {
                    Text("This folder couldn’t be read.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Allow Folder Access…") { requestAccess(directory) }
                        .controlSize(.small)
                }
                .padding(6)
            case nil:
                ProgressView()
                    .controlSize(.small)
                    .padding(6)
                    .accessibilityLabel("Loading folder")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, depth > 0 && depth <= 4 ? 12 : 0)
        .background(alignment: .leading) {
            if depth > 0 && depth <= 4 {
                Rectangle()
                    .fill(.quaternary)
                    .frame(width: 1)
                    .padding(.leading, 5)
                    .accessibilityHidden(true)
            }
        }
        .task(id: revision) {
            // A lazy subtree can reappear when scrolled back into view.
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
        let isCurrent = currentDocument == entry.url
        let isSelected = selectedFolder == entry.url || (selectedFolder == nil && isCurrent)
        let isExpanded = expandedFolders.contains(entry.url)
        let unavailable = entry.kind == .unavailable

        return HStack(spacing: 1) {
            if entry.kind == .folder {
                Button {
                    if isExpanded {
                        expandedFolders.remove(entry.url)
                    } else {
                        expandedFolders.insert(entry.url)
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 24)
                }
                .buttonStyle(ReaderButtonStyle(isSelected: false))
                .accessibilityLabel(isExpanded ? "Collapse \(entry.name)" : "Expand \(entry.name)")
            } else {
                Spacer().frame(width: 18)
            }

            Button {
                switch entry.kind {
                case .folder: selectedFolder = entry.url
                case .pdf:
                    selectedFolder = nil
                    openFile(entry.url)
                case .unavailable: break
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: entry.kind.symbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    Text(entry.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.callout.weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(unavailable ? .tertiary : .primary)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            }
            .buttonStyle(ReaderButtonStyle(isSelected: isSelected, selectionColor: Color(nsColor: .systemTeal)))
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if entry.kind == .folder { visit(entry.url) }
            })
            .disabled(unavailable)
            .accessibilityLabel(entry.name)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAction(named: Text("Open")) {
                switch entry.kind {
                case .folder: visit(entry.url)
                case .pdf: openFile(entry.url)
                case .unavailable: break
                }
            }
            .help(entry.kind == .folder ? "\(entry.name) · Double-click to open" : entry.name)
        }
    }
}

private nonisolated struct FolderEntry: Identifiable, Sendable {
    enum Kind: Sendable {
        case folder
        case pdf
        case unavailable

        var symbol: String {
            switch self {
            case .folder: "folder"
            case .pdf: "doc.richtext"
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
            if values?.isDirectory == true, values?.isPackage != true {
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
