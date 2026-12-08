import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

private struct ReaderSession: Codable, Equatable {
    let files: [RecentPDF]
    let selectedURL: URL?
    let showsHome: Bool
    var splitURLs: [URL]? = nil
    var splitRatio: Double? = nil
    var sidebarLayout: ReaderSidebarLayout? = nil
    var showsSearch: Bool? = nil
}

struct ContentView: View {
    var didRestoreSession: Binding<Bool> = .constant(false)
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appearsActive) private var appearsActive
    @State private var didLoadSession = false
    @State private var tabs: [OpenedPDF] = []
    @State private var selectedTabIndex = 0
    @State private var splitIDs: [UUID] = []
    @State private var splitPicker = false
    @State private var pendingSplit = false
    @State private var tabDrop: (UUID, CGPoint)?
    @State private var canvasFrame = CGRect.zero
    @State private var splitHandle = PDFSplitHandle()
    @State private var sidebars = WorkspaceSidebarState()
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
        ReaderSession(files: tabs.map(\.recentFile), selectedURL: selectedTab?.recentFile.url, showsHome: isHome, splitURLs: splitIDs.compactMap { id in tabs.first { $0.id == id }?.recentFile.url }, splitRatio: Double(splitHandle.ratio), sidebarLayout: sidebars.layout, showsSearch: sidebars.showsSearch)
    }

    private var recentFiles: [RecentPDF] {
        (try? JSONDecoder().decode([RecentPDF].self, from: recentPDFData)) ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            if !tabs.isEmpty {
                documentBar
                    .modifier(WorkspacePanel())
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
        .coordinateSpace(name: "workspaceWindow")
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
        .fileImporter(isPresented: $splitPicker, allowedContentTypes: [.pdf]) { result in
            if case .success = result { pendingSplit = true; openPDF(result) }
        }
        .fileImporter(isPresented: $showsFilePicker, allowedContentTypes: [.pdf], onCompletion: { openPDF($0) })
        .sheet(item: $lockedPDF, onDismiss: { pendingSplit = false }) { pdf in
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
        .onChange(of: isSplitVisible, initial: true) { _, visible in
            if visible { splitHandle.restoreSplit() }
        }
        .onChange(of: readerSession) { _, _ in storeSessionIfActive() }
        .onChange(of: appearsActive) { _, active in
            if active { storeSessionIfActive() }
        }
    }

    private func workspace(_ tab: OpenedPDF, canvasOnly: Bool = false, content: AnyView? = nil) -> some View {
        WorkspaceView(tab: tab, isActive: tab.id == selectedTabID && !isHome,
                      folderAccess: folderAccess, favoriteFolders: favoriteFolders,
                      openDocumentURLs: tabs.map { $0.recentFile.url }, openFile: { openPDF(.success($0)) },
                      saveComment: { _ = save(tab) }, runtime: tab.workspace, sidebars: sidebars,
                      paneContent: content, canvasOnly: canvasOnly, openSplit: { splitPicker = true })
    }

    private var isSplitVisible: Bool {
        splitIDs.count == 2 && selectedTabID.map { splitIDs.contains($0) } == true
    }

    private var visibleTabs: [OpenedPDF] {
        let ids = isSplitVisible ? splitIDs : selectedTabID.map { [$0] } ?? []
        return ids.compactMap { id in tabs.first { $0.id == id && !$0.document.isLocked } }
    }

    private var documentReaders: some View {
        Group {
            if let selectedTab, !selectedTab.document.isLocked {
                workspace(selectedTab, content: AnyView(
                    HSplitView {
                        ForEach(visibleTabs) { tab in
                            VStack(spacing: 0) {
                                if isSplitVisible {
                                    HStack {
                                        Text(tab.filename).lineLimit(1).font(.system(size: 12, weight: tab.id == selectedTabID ? .medium : .regular))
                                        Spacer()
                                        Button { splitIDs = [] } label: { Image(systemName: "rectangle") }
                                            .buttonStyle(.plain).help("Return to Single View")
                                    }.padding(8)
                                    .foregroundStyle(tab.id == selectedTabID ? Color(white: 0.12) : WorkspaceColors(dark: colorScheme == .dark).text)
                                    .background(tab.id == selectedTabID ? Color(white: 0.82) : Color.clear)
                                }
                                workspace(tab, canvasOnly: true)
                            }
                            .padding(.horizontal, isSplitVisible ? 6 : 0)
                            .frame(minWidth: 240)
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("PDF pane: \(tab.filename)")
                            .accessibilityValue(tab.id == selectedTabID ? "Active" : "Inactive")
                            .accessibilityAction(named: Text("Activate PDF")) { selectTab(tab) }
                            .background(PaneActivation(activate: { selectTab(tab) }, splitViewFound: { splitHandle.view = $0 }))
                        }
                    }
                    .overlay {
                        if isSplitVisible { PDFSplitDivider(handle: splitHandle) }
                    }
                    .background(GeometryReader { geometry in
                        Color.clear.onAppear { canvasFrame = geometry.frame(in: .named("workspaceWindow")) }
                            .onChange(of: geometry.frame(in: .named("workspaceWindow"))) { _, frame in canvasFrame = frame }
                    })
                    .overlay {
                        if let drop = tabDrop, canvasFrame.contains(drop.1) {
                            HStack {
                                dropTarget("View on Left", selected: drop.1.x < canvasFrame.midX)
                                dropTarget("View on Right", selected: drop.1.x >= canvasFrame.midX)
                            }.padding(12).allowsHitTesting(false)
                        }
                    }
                ))
            }
        }
    }

    private func dropTarget(_ title: String, selected: Bool) -> some View {
        Text(title).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.accentColor.opacity(selected ? 0.22 : 0.06))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(selected ? 0.8 : 0.2)))
    }

    private func placeInSplit(_ tab: OpenedPDF, right: Bool? = nil) {
        guard let current = selectedTab else { pendingSplit = false; return }
        if current.id == tab.id && (right == nil || splitIDs.count != 2) { pendingSplit = false; return }
        if !isSplitVisible {
            splitHandle.equalizeNextSplit()
            splitIDs = [current.id, tab.id]
        }
        let slot = right.map { $0 ? 1 : 0 } ?? (splitIDs.firstIndex(of: current.id) == 0 ? 1 : 0)
        if splitIDs.contains(tab.id) {
            if splitIDs[slot] != tab.id { splitIDs.swapAt(0, 1) }
        } else { splitIDs[slot] = tab.id }
        let active = selectedTabID
        tabs = DocumentTabOrdering.connected(tabs, group: splitIDs)
        if let active, let index = tabs.firstIndex(where: { $0.id == active }) { selectedTabIndex = index }
        pendingSplit = false
        selectTab(tab)
    }

    private var documentBar: some View {
        DocumentTabBar(tabs: tabs, selectedID: isHome ? nil : selectedTabID,
                       select: selectTab, close: requestClose, reorder: reorderTab, splitIDs: splitIDs,
                       dragIntoWorkspace: { id, point, ended in
                           tabDrop = ended ? nil : (id, point)
                           if ended, canvasFrame.contains(point), let tab = tabs.first(where: { $0.id == id }) {
                               placeInSplit(tab, right: point.x >= canvasFrame.midX)
                           }
                       })
            .onChange(of: selectedTabID, initial: true) { _, selectedID in
                if let selectedID { documentHistory.visit(selectedID) }
            }
    }

    private func reorderTab(_ id: UUID, relativeTo target: UUID, after: Bool) {
        let selected = selectedTabID
        tabs = DocumentTabOrdering.reordered(tabs, moving: id, relativeTo: target, after: after, group: splitIDs)
        if let selected, let index = tabs.firstIndex(where: { $0.id == selected }) { selectedTabIndex = index }
    }

    private func selectTab(_ tab: OpenedPDF) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if pendingSplit { placeInSplit(tab); return }
        if isSplitVisible && !splitIDs.contains(tab.id) { splitHandle.rememberRatio() }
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
            pendingSplit = false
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
        splitIDs = (saved.splitURLs ?? []).compactMap { url in restored.first { $0.recentFile.url == url }?.id }
        if splitIDs.count != 2 { splitIDs = [] }
        let restoredSelection = selectedIndex.flatMap { restored.indices.contains($0) ? restored[$0].id : nil }
        tabs = DocumentTabOrdering.connected(tabs, group: splitIDs)
        selectedTabIndex = tabs.firstIndex { $0.id == restoredSelection } ?? 0
        splitHandle.ratio = CGFloat(min(0.95, max(0.05, saved.splitRatio ?? 0.5)))
        sidebars.layout = saved.sidebarLayout ?? selectedTab?.readingState.sidebar ?? ReaderSidebarLayout()
        sidebars.showsSearch = saved.showsSearch ?? selectedTab?.readingState.showsSearch ?? false
        showsHome = saved.showsHome || restored.isEmpty
        if !isHome, let selectedTab, selectedTab.document.isLocked { lockedPDF = selectedTab }
    }

    private func storeSessionIfActive() {
        guard didLoadSession, appearsActive, let data = try? JSONEncoder().encode(readerSession) else { return }
        if data != sessionData { sessionData = data }
    }

    private func showPDF(_ pdf: OpenedPDF) {
        guard pdf.document.pageCount > 0 else {
            pendingSplit = false
            openError = "“\(pdf.filename)” has no pages to display."
            return
        }
        if isSplitVisible { splitHandle.rememberRatio() }
        let splitAnchor = selectedTab
        preparePDF(pdf)
        let nextIndex = min(selectedTabIndex + 1, tabs.count)
        tabs.insert(pdf, at: nextIndex)
        documentHistory.visit(pdf.id)
        selectedTabIndex = nextIndex
        showsHome = false
        recordRecent(pdf.recentFile)
        let active = selectedTabID
        tabs = DocumentTabOrdering.connected(tabs, group: splitIDs)
        if let active, let index = tabs.firstIndex(where: { $0.id == active }) { selectedTabIndex = index }
        if pendingSplit, let splitAnchor {
            selectedTabIndex = tabs.firstIndex { $0.id == splitAnchor.id } ?? 0
            placeInSplit(pdf)
        }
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
        if splitIDs.contains(tab.id) {
            let remaining = splitIDs.first { $0 != tab.id }
            let wasVisible = isSplitVisible
            splitIDs = []
            if wasVisible, let remaining, let next = tabs.firstIndex(where: { $0.id == remaining }) { selectedTabIndex = next }
        }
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
    static func workspaceFixture(tabs: [OpenedPDF], home: Bool, defaults: UserDefaults, split: Bool = false, sidebars: WorkspaceSidebarState? = nil) -> Self {
        var view = Self()
        view._sidebars = State(initialValue: sidebars ?? WorkspaceSidebarState(layout: tabs.first?.readingState.sidebar ?? ReaderSidebarLayout(),
            showsSearch: tabs.first?.readingState.showsSearch ?? false))
        view._tabs = State(initialValue: tabs)
        view._splitIDs = State(initialValue: split ? Array(tabs.prefix(2).map(\.id)) : [])
        view._showsHome = State(initialValue: home)
        view._didLoadSession = State(initialValue: true)
        view._favoriteFolders = State(initialValue: FavoriteFolders(defaults: defaults))
        return view
    }
}
#endif
