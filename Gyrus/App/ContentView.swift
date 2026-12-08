import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

private struct ReaderSession: Codable, Equatable {
    let files: [RecentPDF]
    let selectedURL: URL?
    let showsHome: Bool
}

struct ContentView: View {
    var didRestoreSession: Binding<Bool> = .constant(false)
    @Environment(\.appearsActive) private var appearsActive
    @State private var didLoadSession = false
    @State private var tabs: [OpenedPDF] = []
    @State private var selectedTabIndex = 0
    @State private var documentHistory = DocumentNavigationHistory()
    @State private var lockedPDF: OpenedPDF?
    @State private var showsFilePicker = false
    @State private var openError: String?
    @State private var saveError: String?
    @State private var showsHome = true
    @State private var tabToClose: OpenedPDF?
    @State private var folderAccess = FolderAccess()
    @State private var favoriteFolders = FavoriteFolders()
    @AppStorage("recentPDFs") private var recentPDFData = Data()
    @AppStorage("readerSession") private var sessionData = Data()

    private var selectedTab: OpenedPDF? {
        tabs.indices.contains(selectedTabIndex) ? tabs[selectedTabIndex] : nil
    }

    private var selectedTabID: UUID? { selectedTab?.id }
    private var isHome: Bool { showsHome || tabs.isEmpty }
    private var readerSession: ReaderSession {
        ReaderSession(files: tabs.map(\.recentFile), selectedURL: selectedTab?.recentFile.url, showsHome: isHome)
    }

    private var recentFiles: [RecentPDF] {
        (try? JSONDecoder().decode([RecentPDF].self, from: recentPDFData)) ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            if !tabs.isEmpty {
                documentBar
                WorkspaceDivider()
            }
            ZStack {
                if !tabs.isEmpty {
                    documentReaders
                        .opacity(isHome ? 0 : 1)
                        .allowsHitTesting(!isHome)
                        .accessibilityHidden(isHome)
                        .disabled(isHome)
                }
                if isHome {
                    HomeView(recentFiles: recentFiles, openFile: { showsFilePicker = true }, openRecent: reopenPDF)
                } else if let selectedTab, selectedTab.document.isLocked {
                    Button("Unlock \(selectedTab.filename)") { lockedPDF = selectedTab }
                }
            }
        }
        .frame(minWidth: 960, minHeight: 600)
        .toolbar {
            if isHome {
                ToolbarItem(placement: .principal) {
                    Text("Gyrus")
                        .font(.system(size: 13, weight: .semibold))
                }
                .sharedBackgroundVisibility(.hidden)
            } else if let selectedTab {
                ReaderWindowToolbar(
                    tab: selectedTab, goHome: { showsHome = true },
                    goBack: documentHistory.canGoBack ? { navigateDocumentHistory(back: true) } : nil,
                    goForward: documentHistory.canGoForward ? { navigateDocumentHistory(back: false) } : nil,
                    save: { save(selectedTab) }, saveAs: { saveAs(selectedTab) },
                    openPDF: { showsFilePicker = true }
                )
            }
        }
        .fileImporter(isPresented: $showsFilePicker, allowedContentTypes: [.pdf], onCompletion: { openPDF($0) })
        .sheet(item: $lockedPDF) { pdf in
            PDFPasswordSheet(filename: pdf.filename) { password in
                guard pdf.unlock(with: password) else { return false }
                lockedPDF = nil
                if pdf.document.pageCount == 0 {
                    closeTab(pdf)
                    openError = "“\(pdf.filename)” has no pages to display."
                } else if tabs.contains(where: { $0.id == pdf.id }) {
                    preparePDF(pdf)
                    selectTab(pdf)
                } else {
                    showPDF(pdf)
                }
                return true
            }
        }
        .alert("Couldn’t Open PDF", isPresented: Binding(
            get: { openError != nil },
            set: { if !$0 { openError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(openError ?? "")
        }
        .alert("Couldn’t Save PDF", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
        .alert("Save changes before closing?", isPresented: Binding(
            get: { tabToClose != nil },
            set: { if !$0 { tabToClose = nil } }
        ), presenting: tabToClose) { tab in
            Button("Save") {
                if save(tab) { closeTab(tab) }
            }
            Button("Discard Changes", role: .destructive) { closeTab(tab) }
            Button("Cancel", role: .cancel) {}
        } message: { tab in
            Text("“\(tab.filename)” has unsaved changes.")
        }
        .modifier(WorkspaceScope(enabled: true))
        .onAppear(perform: restoreSession)
        .onChange(of: readerSession) { _, _ in storeSessionIfActive() }
        .onChange(of: appearsActive) { _, active in
            if active { storeSessionIfActive() }
        }
    }

    private var documentReaders: some View {
        ZStack {
            ForEach(tabs.filter { !$0.document.isLocked }) { tab in
                let isSelected = tab.id == selectedTabID
                WorkspaceView(tab: tab, isActive: isSelected && !isHome,
                               folderAccess: folderAccess, favoriteFolders: favoriteFolders,
                               openDocumentURLs: tabs.map { $0.recentFile.url }, openFile: { openPDF(.success($0)) },
                               saveComment: { _ = save(tab) })
                    .opacity(isSelected ? 1 : 0)
                    .allowsHitTesting(isSelected)
                    .accessibilityHidden(!isSelected)
                    .disabled(!isSelected)
            }
        }
    }

    private var documentBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(tabs) { tab in
                        WorkspaceDocumentTab(
                            tab: tab, selected: tab.id == selectedTabID && !isHome,
                            select: { selectTab(tab) },
                            close: { requestClose(tab) },
                            reorder: { id, after in reorderTab(id, relativeTo: tab.id, after: after) }
                        )
                        .id(tab.id)
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 40)
            }
            .scrollIndicators(.hidden)
            .accessibilityLabel("Document tabs")
            .onChange(of: selectedTabID, initial: true) { _, selectedID in
                if let selectedID {
                    documentHistory.visit(selectedID)
                    proxy.scrollTo(selectedID)
                }
            }
        }
    }

    private func reorderTab(_ id: UUID, relativeTo target: UUID, after: Bool) {
        let selected = selectedTabID
        tabs = DocumentTabOrdering.reordered(tabs, moving: id, relativeTo: target, after: after)
        if let selected, let index = tabs.firstIndex(where: { $0.id == selected }) { selectedTabIndex = index }
    }

    private func selectTab(_ tab: OpenedPDF) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        documentHistory.visit(tab.id)
        selectedTabIndex = index
        showsHome = false
        if tab.document.isLocked { lockedPDF = tab }
    }

    private func navigateDocumentHistory(back: Bool) {
        let id = back ? documentHistory.goBack() : documentHistory.goForward()
        guard let id, let tab = tabs.first(where: { $0.id == id }) else { return }
        selectTab(tab)
    }

    private func requestClose(_ tab: OpenedPDF) {
        if tab.hasChanges {
            tabToClose = tab
        } else {
            closeTab(tab)
        }
    }

    private func reopenPDF(_ recent: RecentPDF) {
        do {
            openPDF(.success(try recent.resolveURL()), previousURL: recent.url)
        } catch {
            openError = "“\(recent.filename)” is no longer available. Find it again with Open File."
        }
    }

    private func openPDF(_ result: Result<URL, Error>, previousURL: URL? = nil) {
        do {
            let url = try result.get()
            if let index = tabs.firstIndex(where: { $0.recentFile.url == url.standardizedFileURL }) {
                selectTab(tabs[index])
                return
            }
            let pdf = try loadPDF(at: url, previousURL: previousURL)
            if pdf.document.isLocked {
                lockedPDF = pdf
            } else {
                showPDF(pdf)
            }
        } catch {
            openError = error.localizedDescription
        }
    }

    private func loadPDF(at url: URL, previousURL: URL?) throws -> OpenedPDF {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let document = PDFDocument(data: data) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "“\(url.lastPathComponent)” could not be read as a PDF."
            ])
        }
        let previousState = previousURL.flatMap { PDFReadingState.load(for: $0) }
        let readingState = PDFReadingState.load(for: url) ?? previousState ??
            PDFReadingState(sidebar: selectedTab?.readingState.sidebar ?? ReaderSidebarLayout())
        return OpenedPDF(recentFile: RecentPDF(url: url), document: document, data: data, url: url,
                         readingState: readingState)
    }

    private func restoreSession() {
        guard !didLoadSession else { return }
        defer { didLoadSession = true }
        guard !didRestoreSession.wrappedValue else { return }
        didRestoreSession.wrappedValue = true
        guard let saved = try? JSONDecoder().decode(ReaderSession.self, from: sessionData) else { return }
        var restored: [OpenedPDF] = []
        var selectedIndex: Int?
        for file in saved.files {
            guard let url = try? file.resolveURL(),
                  let pdf = try? loadPDF(at: url, previousURL: file.url),
                  pdf.document.isLocked || pdf.document.pageCount > 0 else { continue }
            if let index = restored.firstIndex(where: { $0.recentFile.url == pdf.recentFile.url }) {
                if file.url == saved.selectedURL { selectedIndex = index }
                continue
            }
            if file.url == saved.selectedURL { selectedIndex = restored.count }
            if !pdf.document.isLocked { preparePDF(pdf) }
            restored.append(pdf)
        }
        tabs = restored
        selectedTabIndex = selectedIndex ?? 0
        showsHome = saved.showsHome || restored.isEmpty
        if !isHome, let selectedTab, selectedTab.document.isLocked { lockedPDF = selectedTab }
    }

    private func storeSessionIfActive() {
        guard didLoadSession, appearsActive, let data = try? JSONEncoder().encode(readerSession) else { return }
        if data != sessionData { sessionData = data }
    }

    private func showPDF(_ pdf: OpenedPDF) {
        guard pdf.document.pageCount > 0 else {
            openError = "“\(pdf.filename)” has no pages to display."
            return
        }
        preparePDF(pdf)
        let nextIndex = min(selectedTabIndex + 1, tabs.count)
        tabs.insert(pdf, at: nextIndex)
        documentHistory.visit(pdf.id)
        selectedTabIndex = nextIndex
        showsHome = false
        recordRecent(pdf.recentFile)
    }

    private func preparePDF(_ pdf: OpenedPDF) {
        pdf.readingState.page = min(max(1, pdf.readingState.page), pdf.document.pageCount)
        pdf.readingState.zoomPercent = min(max(50, pdf.readingState.zoomPercent), 400)
        pdf.readingState.store(for: pdf.recentFile.url)
    }

    @discardableResult
    private func save(_ tab: OpenedPDF) -> Bool {
        do {
            try tab.save()
            return true
        } catch {
            saveError = error.localizedDescription
            if (error as NSError).code == NSFileWriteNoPermissionError {
                saveError = "Use Save As to save your edits to a different file."
            }
            return false
        }
    }

    private func saveAs(_ tab: OpenedPDF) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = tab.filename
        panel.directoryURL = tab.recentFile.url.deletingLastPathComponent()

        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            guard !tabs.contains(where: { $0.id != tab.id && $0.recentFile.url == url.standardizedFileURL }) else {
                saveError = "A PDF at that location is already open. Choose a different filename."
                return
            }
            do {
                try tab.write(to: url)
                recordRecent(tab.recentFile)
            } catch {
                saveError = error.localizedDescription
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: complete)
        } else {
            panel.begin(completionHandler: complete)
        }
    }

    private func recordRecent(_ file: RecentPDF) {
        let newRecentFiles = [file] + recentFiles.filter { $0.id != file.id }
        if let data = try? JSONEncoder().encode(Array(newRecentFiles.prefix(30))) {
            recentPDFData = data
        }
    }

    private func closeTab(_ tab: OpenedPDF) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: index)
        documentHistory.retainOpenDocuments(Set(tabs.map(\.id)))
        if tabs.isEmpty {
            selectedTabIndex = 0
            showsHome = true
        } else if index < selectedTabIndex {
            selectedTabIndex -= 1
        } else if index == selectedTabIndex {
            selectedTabIndex = min(index, tabs.count - 1)
        }
    }
}

// Flat document navigation; elevation and lighting belong to the navigation rail.
private struct WorkspaceDocumentTab: View {
    let tab: OpenedPDF
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
    let reorder: (UUID, Bool) -> Void
    @State private var width: CGFloat = 1
    @State private var dropTargeted = false
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    private var showsClose: Bool { selected || hovered }
    private var colors: WorkspaceColors { WorkspaceColors(dark: scheme == .dark) }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) {
                HStack(spacing: 6) {
                    Text(tab.filename)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? colors.text : colors.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if tab.hasChanges {
                        Circle().fill(colors.secondary).frame(width: 5, height: 5)
                    }
                }
                .frame(minWidth: 80, maxWidth: 260, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(tab.hasChanges ? "Unsaved changes" : "")
            .accessibilityAction(named: Text("Close Tab"), close)
            .help(tab.filename)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(colors.secondary)
                    .frame(width: 20, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(showsClose ? 1 : 0)
            .allowsHitTesting(showsClose)
            .disabled(!showsClose)
            .accessibilityHidden(!showsClose)
            .accessibilityLabel("Close \(tab.filename)")
            .help("Close \(tab.filename)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? colors.panel : colors.text.opacity(hovered ? 0.025 : 0))
                .overlay(alignment: .top) {
                    if selected {
                        Color.white.opacity(scheme == .dark ? 0.06 : 0.7)
                            .frame(height: 1).padding(.horizontal, 6)
                    }
                }
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onHover { hovered = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .draggable(DocumentTabDrag(id: tab.id))
        .dropDestination(for: DocumentTabDrag.self) { items, location in
            guard let item = items.first else { return false }
            reorder(item.id, location.x > width / 2)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 6).strokeBorder(colors.accent, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }
}

#Preview {
    ContentView()
        .frame(width: 1280, height: 820)
}

#Preview("Minimum Window, Light") {
    ContentView()
        .frame(width: 960, height: 600)
        .preferredColorScheme(.light)
}

#if DEBUG
// Deterministic workspace rendering without restoring a user's session or favorites.
extension ContentView {
    static func workspaceFixture(tabs: [OpenedPDF], home: Bool, defaults: UserDefaults) -> Self {
        var view = Self()
        view._tabs = State(initialValue: tabs)
        view._showsHome = State(initialValue: home)
        view._didLoadSession = State(initialValue: true)
        view._favoriteFolders = State(initialValue: FavoriteFolders(defaults: defaults))
        return view
    }
}
#endif
