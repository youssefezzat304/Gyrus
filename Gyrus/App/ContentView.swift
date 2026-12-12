import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

private extension Notification.Name {
    static let refreshOpenPDFs = Self("Gyrus.refreshOpenPDFs")
}

private struct ReaderSession: Codable, Equatable {
    let files: [RecentDocument]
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
    @State private var tabs: [OpenedDocument] = []
    @State private var selectedTabIndex = 0
    @State private var splitIDs: [UUID] = []
    @State private var splitPicker = false
    @State private var pendingSplit = false
    @State private var tabDrop: (UUID, CGPoint)?
    @State private var canvasFrame = CGRect.zero
    @State private var splitHandle = PDFSplitHandle()
    @State private var overlayRegions = WorkspaceOverlayRegions()
    @State private var sidebars = WorkspaceSidebarState()
    @State private var documentHistory = DocumentNavigationHistory()
    @State private var lockedPDF: OpenedDocument?
    @State private var showsFilePicker = false
    @State private var openError: String?
    @State private var openWarning: String?
    @State private var isLoading = false
    @State private var isRefreshingPDFs = false
    @State private var refreshError: String?
    @State private var queuedOpens: [(url: URL, previousURL: URL?, asPreview: Bool)] = []
    @State private var saveError: String?
    @State private var showsHome = true
    @State private var closingTabs: Set<UUID> = []
    @State private var closeTasks: [UUID: Task<Void, Never>] = [:]
    @State private var closeActivities: [UUID: UUID] = [:]
    @State private var showsRecovery = false
    @State private var tabToClose: OpenedDocument?
    @State private var folderAccess = FolderAccess()
    @State private var favoriteFolders = FavoriteFolders()
    @AppStorage("recentPDFs") private var recentPDFData = Data()
    @AppStorage("recentFolders") private var recentFolderData = Data()
    @AppStorage("readerSession") private var sessionData = Data()
    @AppStorage(SettingsKey.restoreTabs) private var restoreTabs = true
    @AppStorage(SettingsKey.previewFiles) private var previewFiles = true
    @AppStorage(SettingsKey.defaultZoom) private var defaultZoom = 100
    @AppStorage(SettingsKey.continuousScrolling) private var continuousScrolling = true
    @AppStorage(SettingsKey.sideBySide) private var sideBySide = false
    @AppStorage(SettingsKey.autoRefreshPDFs) private var autoRefreshPDFs = true

    private var selectedTab: OpenedDocument? {
        tabs.indices.contains(selectedTabIndex) ? tabs[selectedTabIndex] : nil
    }

    private var selectedTabID: UUID? { selectedTab?.id }
    private var monitoredPDFIDs: Set<UUID> {
        guard autoRefreshPDFs else { return [] }
        return Set(tabs.filter { !$0.capabilities.isImage }.map(\.id))
    }
    private var isHome: Bool { showsHome || tabs.isEmpty }
    private var readerSession: ReaderSession {
        let persistentTabs = tabs.filter { !$0.isPreview }
        let selectedURL = selectedTab.flatMap { $0.isPreview ? nil : $0.recentFile.url } ?? persistentTabs.last?.recentFile.url
        return ReaderSession(files: persistentTabs.map(\.recentFile), selectedURL: selectedURL, showsHome: isHome || persistentTabs.isEmpty, splitURLs: splitIDs.compactMap { id in tabs.first { $0.id == id }?.recentFile.url }, splitRatio: Double(splitHandle.ratio), sidebarLayout: sidebars.layout, showsSearch: sidebars.showsSearch)
    }

    private var recentFiles: [RecentDocument] {
        (try? JSONDecoder().decode([RecentDocument].self, from: recentPDFData)) ?? []
    }

    private var recentFolders: [URL] {
        if let folders = try? JSONDecoder().decode([URL].self, from: recentFolderData) { return folders }
        let folders = FolderOpenFileCounts(openDocumentURLs: recentFiles.map(\.url)).folders
        return Array(folders.prefix(10))
    }

    private var documentContent: some View {
        VStack(spacing: 0) {
            if !tabs.isEmpty {
                documentBar
                    .modifier(WorkspacePanel())
                WorkspaceDivider()
            }
            if let tab = selectedTab, let error = tab.commentSaveError {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    Button("Retry") { tab.retryCommentAutosave() }
                }.padding(8)
            }
            if let tab = selectedTab, let error = tab.recoveryError {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    Button("Retry") { tab.retryHistoryPersistence() }
                    Button("Save As…") { saveAs(tab) }
                        .disabled(tab.showsHistoryBranchWarning)
                    Button("Export Open Copy…") { saveAs(tab, emergency: true) }
                }.padding(8)
            }
            if let warning = selectedTab?.saveWarning {
                Label(warning, systemImage: "exclamationmark.triangle").padding(8)
            }
            if autoRefreshPDFs && !isHome {
                ForEach(visibleTabs.filter(\.hasDeferredDiskRefresh)) { tab in
                    Label("“\(tab.filename)” changed on disk. Your unsaved edits are still open.", systemImage: "exclamationmark.circle")
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .modifier(WorkspacePanel())
                    WorkspaceDivider()
                }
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
                    HomeView(recentFiles: recentFiles, openFile: { showsFilePicker = true }, openRecent: reopenDocument)
                        .modifier(DocumentFileDrop(open: { openDocument(.success($0)) }))
                } else if let selectedTab, selectedTab.document.isLocked {
                    Button("Unlock \(selectedTab.filename)") { lockedPDF = selectedTab }
                }
            }
        }
        .background(RecoveryWindowGuard(documents: tabs, select: selectTab))
        .background(OverlayRegionAnchor(regions: overlayRegions, workspace: true))
        .coordinateSpace(name: "workspaceWindow")
        .frame(minWidth: 960, minHeight: 600)
        .toolbar {
            if isHome {
                ToolbarItem(placement: .principal) {
                    HStack {
                        Text(BackgroundActivityRegistry.shared.activity(for: nil)?.displayLabel(for: nil) ?? "Gyrus")
                            .font(.system(size: 11, weight: .medium))
                        if let activity = BackgroundActivityRegistry.shared.activity(for: nil) {
                            ProgressView().controlSize(.small).accessibilityLabel(activity.displayLabel(for: nil))
                        }
                    }
                    .onChange(of: BackgroundActivityRegistry.shared.activity(for: nil)?.displayLabel(for: nil)) { _, status in announceBackgroundActivity(status) }
                }
                .sharedBackgroundVisibility(.hidden)
            } else if let selectedTab {
                ReaderWindowToolbar(
                    tab: selectedTab, goHome: { showsHome = true },
                    goBack: documentHistory.canGoBack ? { navigateDocumentHistory(back: true) } : nil,
                    goForward: documentHistory.canGoForward ? { navigateDocumentHistory(back: false) } : nil,
                    activity: BackgroundActivityRegistry.shared.activity(for: selectedTab.id),
                    refreshPDFs: isRefreshingPDFs ? nil : {
                        NotificationCenter.default.post(name: .refreshOpenPDFs, object: nil)
                    },
                    save: { save(selectedTab) }, saveAs: { saveAs(selectedTab) },
                    exportImage: selectedTab.capabilities.isImage ? { asPDF in exportImage(selectedTab, asPDF: asPDF) } : nil,
                    openDocument: { showsFilePicker = true }
                )
            }
        }
    }

    private var openingContent: some View {
        documentContent
        .fileImporter(isPresented: $splitPicker, allowedContentTypes: ImageDocumentIO.openTypes) { result in
            if case .success = result { pendingSplit = true; openDocument(result) }
        }
        .fileImporter(isPresented: $showsFilePicker, allowedContentTypes: ImageDocumentIO.openTypes, onCompletion: { openDocument($0) })
        .sheet(item: $lockedPDF, onDismiss: { pendingSplit = false }) { pdf in
            PDFPasswordSheet(filename: pdf.filename) { password in
                guard pdf.unlock(with: password) else { return false }
                lockedPDF = nil
                if pdf.document.pageCount == 0 {
                    closeTab(pdf)
                    openError = "“\(pdf.filename)” has no pages to display."
                } else if tabs.contains(where: { $0.id == pdf.id }) {
                    prepareDocument(pdf)
                    selectTab(pdf)
                } else {
                    showDocument(pdf)
                }
                return true
            }
        }
        .alert("Couldn’t Open File", isPresented: Binding(
            get: { openError != nil },
            set: { if !$0 { openError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(openError ?? "")
        }
        .alert("Some PDFs Couldn’t Be Refreshed", isPresented: Binding(
            get: { refreshError != nil },
            set: { if !$0 { refreshError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(refreshError ?? "")
        }
        .alert("Couldn’t Save File", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private var commandContent: some View {
        openingContent
        .alert("Save changes before closing?", isPresented: Binding(
            get: { tabToClose != nil },
            set: { if !$0 { tabToClose = nil } }
        ), presenting: tabToClose) { tab in
            Button("Save") {
                _ = save(tab, closeAfter: true)
            }
            Button("Discard Changes", role: .destructive) {
                Task { @MainActor in
                    do { try await tab.discardRecoveryAsync(); closeTab(tab) }
                    catch { saveError = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { tab in
            Text("“\(tab.filename)” has unsaved changes.")
        }
        .alert("Delete later history?", isPresented: Binding(
            get: { selectedTab?.showsHistoryBranchWarning == true },
            set: { selectedTab?.showsHistoryBranchWarning = $0 }
        )) {
            Button("Proceed", role: .destructive) { selectedTab?.proceedWithHistoryBranchEdit() }
            Button("Cancel", role: .cancel) { selectedTab?.cancelHistoryBranchEdit() }
        } message: {
            Text("Editing from this restored state will permanently delete all later history. Choose Proceed to delete it and apply your edit, or Cancel to keep it.")
        }
        .focusedSceneValue(\.documentActions, DocumentActions(
            open: { showsFilePicker = true },
            save: !isHome && selectedTab?.hasSaveableChanges == true ? { if let selectedTab { _ = save(selectedTab) } } : nil,
            saveAs: !isHome ? { if let selectedTab { saveAs(selectedTab) } } : nil,
            exportImage: !isHome && selectedTab?.capabilities.isImage == true ? { asPDF in
                if let selectedTab { exportImage(selectedTab, asPDF: asPDF) }
            } : nil,
            reviewRecovery: { showsRecovery = true }))
        .modifier(WorkspaceScope(enabled: true))
    }

    var body: some View {
        commandContent
        .sheet(isPresented: $showsRecovery) { RecoveryManager(restore: restoreRecoveryRecord) }
        .task {
            if let records = try? await Task.detached(operation: { try RecoveryStore.shared.records(metadataOnly: true) }).value, records.contains(where: { $0.needsRecovery && $0.discardedAt == nil }) { showsRecovery = true }
            let drafts = await Task.detached { CommentRecovery.drafts(root: RecoveryStore.shared.root) }.value
            if !drafts.isEmpty { showsRecovery = true }
            isLoading = true
            await restoreSession()
            isLoading = false
            openNextQueuedFile()
        }
        .task {
            while !Task.isCancelled {
                _ = try? await Task.detached { try RecoveryStore.shared.purge() }.value
                do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            }
        }
        .task(id: monitoredPDFIDs) {
            guard !monitoredPDFIDs.isEmpty else { return }
            await monitorOpenPDFs()
        }
        .onOpenURL { openDocument(.success($0)) }
        .onReceive(NotificationCenter.default.publisher(for: .refreshOpenPDFs)) { _ in
            refreshOpenPDFs()
        }
        .overlay { if isLoading { ProgressView("Opening file…").padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        .alert("Original Image Changed", isPresented: Binding(get: { openWarning != nil }, set: { if !$0 { openWarning = nil } })) {
            Button("OK") {}
        } message: { Text(openWarning ?? "") }
        .onChange(of: isSplitVisible, initial: true) { _, visible in
            if visible { splitHandle.restoreSplit() }
        }
        .onChange(of: readerSession) { _, _ in storeSessionIfActive() }
        .onChange(of: appearsActive) { _, active in
            if active { storeSessionIfActive() } else { for tab in tabs { tab.captureDraftRecovery() } }
        }
    }

    private func restoreRecoveryRecord(_ summary: RecoveryRecord) async throws {
        let activity = BackgroundActivityRegistry.shared.begin("Restoring document", document: selectedTab?.id ?? UUID(), blocksEditing: true, priority: 3)
        defer { BackgroundActivityRegistry.shared.end(activity) }
        let record = try await Task.detached { try RecoveryStore.shared.record(summary.id) ?? summary }.value
        let data = try await Task.detached { try record.history.current }.value
        guard let document = PDFDocument(data: data) else { throw HistoryFailure.invalid }
        let image = record.imageSource.flatMap { source in record.imageMetadata.map { ImageDocumentIO.Payload(source: source, pdf: data, metadata: $0) } }
        let restored = OpenedDocument(recentFile: record.file, document: document, data: data,
            url: record.file.url, readingState: record.readingState, image: image)
        var copy = record
        copy.id = UUID(); copy.discardedAt = nil
        restored.requiresRecoverySaveAs = true
        try await restored.installRecoveredHistory(copy)
        showDocument(restored)
        if record.standaloneSnapshotURL == nil && record.discardedAt == nil {
            do { try await Task.detached { try RecoveryStore.shared.moveToTrash(record.id) }.value }
            catch { restored.recoveryError = "The recovered copy is open. The previous recovery record could not be moved to Trash." }
        }
    }

    private func workspace(_ tab: OpenedDocument, canvasOnly: Bool = false, content: AnyView? = nil) -> some View {
        WorkspaceView(tab: tab, isActive: tab.id == selectedTabID && !isHome,
                      folderAccess: folderAccess, favoriteFolders: favoriteFolders,
                      openDocumentURLs: tabs.map { $0.recentFile.url },
                      recentFolders: recentFolders, recordFolderVisit: recordFolderVisit,
                      openFile: { openDocument(.success($0)) },
                      openBrowserFile: { url, asPreview in openDocument(.success(url), asPreview: asPreview && previewFiles) },
                      runtime: tab.workspace, sidebars: sidebars, overlayRegions: overlayRegions,
                      paneContent: content, canvasOnly: canvasOnly, openSplit: { splitPicker = true },
                      closeSplit: isSplitVisible ? { selectTab(tab); splitIDs = [] } : nil,
                      exportImage: tab.capabilities.isImage ? { asPDF in exportImage(tab, asPDF: asPDF) } : nil)
    }

    private var isSplitVisible: Bool {
        splitIDs.count == 2 && selectedTabID.map { splitIDs.contains($0) } == true
    }

    private var visibleTabs: [OpenedDocument] {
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
                                workspace(tab, canvasOnly: true)
                            }
                            .padding(.horizontal, isSplitVisible ? 6 : 0)
                            .frame(minWidth: 240)
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("PDF pane: \(tab.filename)")
                            .accessibilityValue(tab.id == selectedTabID ? "Active" : "Inactive")
                            .accessibilityAction(named: Text("Activate PDF")) {
                                tab.isPreview = false
                                selectTab(tab)
                            }
                            .background(PaneActivation(overlayRegions: overlayRegions, activate: { clicked in
                                guard !isHome else { return }
                                if clicked { tab.isPreview = false }
                                if tab.id != selectedTabID { selectTab(tab) }
                            }, splitViewFound: { splitHandle.view = $0 }))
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
                        if let drop = tabDrop, !isHome, overlayRegions.acceptsDrop(at: drop.1) {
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

    private func placeInSplit(_ tab: OpenedDocument, right: Bool? = nil) {
        guard let current = selectedTab else { pendingSplit = false; return }
        if current.id == tab.id && (right == nil || splitIDs.count != 2) { pendingSplit = false; return }
        current.isPreview = false
        tab.isPreview = false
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
                           if ended, !isHome, overlayRegions.acceptsDrop(at: point), let tab = tabs.first(where: { $0.id == id }) {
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

    private func selectTab(_ tab: OpenedDocument) {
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

    private func requestClose(_ tab: OpenedDocument) {
        if tab.hasSaveableChanges || tab.hasUnsubmittedComment {
            tabToClose = tab
        } else {
            closeTab(tab)
        }
    }

    private func reopenDocument(_ recent: RecentDocument) {
        do {
            openDocument(.success(try recent.resolveURL()), previousURL: recent.url)
        } catch {
            openError = "“\(recent.filename)” is no longer available. Find it again with Open File."
        }
    }

    private func openDocument(_ result: Result<URL, Error>, previousURL: URL? = nil, asPreview: Bool = false) {
        guard !isLoading else {
            if case .success(let url) = result { queuedOpens.append((url, previousURL, asPreview)) }
            return
        }
        isLoading = true
        let activity = BackgroundActivityRegistry.shared.begin("Opening document", document: selectedTab?.id ?? UUID(), priority: 2)
        Task {
            defer { isLoading = false; BackgroundActivityRegistry.shared.end(activity); openNextQueuedFile() }
            do {
                let url = try result.get()
                if let owner = RecoveryLifecycle.existingWindow(for: url) {
                    owner.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    return
                }
                if let existing = (tabs + [lockedPDF].compactMap { $0 }).first(where: {
                    ImageDocumentIO.sameFile($0.recentFile.url, url) ||
                    ImageDocumentIO.sameFile($0.sourceImageURL, url) ||
                    ImageDocumentIO.sameFile($0.imagePackageURL, url)
                }) {
                    if !asPreview { existing.isPreview = false }
                    if tabs.contains(where: { $0.id == existing.id }) {
                        recordFolderVisit(url.deletingLastPathComponent())
                    }
                    selectTab(existing)
                    return
                }
                let pdf = try await loadDocument(at: url, previousURL: previousURL)
                if let package = pdf.imagePackageURL,
                   let existing = tabs.first(where: { ImageDocumentIO.sameFile($0.imagePackageURL, package) }) {
                    if !asPreview { existing.isPreview = false }
                    recordFolderVisit(url.deletingLastPathComponent())
                    selectTab(existing)
                    return
                }
                pdf.isPreview = asPreview && !pendingSplit
                if pdf.document.isLocked {
                    lockedPDF = pdf
                } else {
                    showDocument(pdf)
                }
            } catch {
                pendingSplit = false
                openError = error.localizedDescription
            }
        }
    }

    private func openNextQueuedFile() {
        guard !queuedOpens.isEmpty else { return }
        let next = queuedOpens.removeFirst()
        openDocument(.success(next.url), previousURL: next.previousURL, asPreview: next.asPreview)
    }

    private func monitorOpenPDFs() async {
        while !Task.isCancelled {
            for tab in tabs where !tab.capabilities.isImage {
                guard !Task.isCancelled else { return }
                await tab.refreshIfChanged()
            }
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
        }
    }

    private func refreshOpenPDFs() {
        guard !isRefreshingPDFs else { return }
        let openPDFs = tabs.filter { !$0.capabilities.isImage }
        guard !openPDFs.isEmpty else { return }
        isRefreshingPDFs = true
        let activity = BackgroundActivityRegistry.shared.begin("Refreshing PDFs", document: selectedTab?.id ?? UUID())
        Task { @MainActor in
            defer { isRefreshingPDFs = false; BackgroundActivityRegistry.shared.end(activity) }
            var failures: [String] = []
            for tab in openPDFs where tabs.contains(where: { $0.id == tab.id }) {
                do {
                    try await tab.refreshFromDisk()
                } catch {
                    if tabs.contains(where: { $0.id == tab.id }) {
                        failures.append("“\(tab.filename)”\n\(error.localizedDescription)")
                    }
                }
            }
            if !failures.isEmpty { refreshError = failures.joined(separator: "\n\n") }
        }
    }

    private func loadDocument(at url: URL, previousURL: URL?) async throws -> OpenedDocument {
        let companion = ImageDocumentIO.isImage(url) ? ImageCompanions.package(for: url) : nil
        let loaded = try await ImageDocumentIO.load(url, companion: companion)
        guard let document = PDFDocument(data: loaded.data) else {
            throw ImageDocumentIO.failure("“\(url.lastPathComponent)” could not be read as a supported document.")
        }
        let previousState = previousURL.flatMap { PDFReadingState.load(for: $0) }
        var defaults = PDFReadingState()
        if loaded.image == nil {
            defaults.zoomPercent = defaultZoom
            defaults.scrollsContinuously = continuousScrolling
            defaults.showsTwoPages = sideBySide
        }
        let state = PDFReadingState.load(for: url) ?? previousState ?? defaults
        let tab = OpenedDocument(recentFile: RecentDocument(url: url), document: document, data: loaded.data, url: url,
                                 readingState: state, image: loaded.image, packageURL: loaded.packageURL)
        if loaded.sourceChanged {
            openWarning = "The original image has changed. Gyrus has opened the saved annotated version to preserve your annotation positions. Open the saved .gyrusimage document to keep working with that version."
        }
        return tab
    }

    private func restoreSession() async {
        guard !didLoadSession else { return }
        defer { didLoadSession = true }
        guard !didRestoreSession.wrappedValue else { return }
        didRestoreSession.wrappedValue = true
        guard restoreTabs, let saved = try? JSONDecoder().decode(ReaderSession.self, from: sessionData) else { return }
        let activity = BackgroundActivityRegistry.shared.begin("Restoring session", document: UUID(), priority: 2)
        defer { BackgroundActivityRegistry.shared.end(activity) }
        var restored: [OpenedDocument] = []
        var selectedIndex: Int?
        for file in saved.files {
            guard let url = try? file.resolveURL(),
                  let pdf = try? await loadDocument(at: url, previousURL: file.url),
                  pdf.document.isLocked || pdf.document.pageCount > 0 else { continue }
            if let index = restored.firstIndex(where: { $0.recentFile.url == pdf.recentFile.url }) {
                if file.url == saved.selectedURL { selectedIndex = index }
                continue
            }
            if file.url == saved.selectedURL { selectedIndex = restored.count }
            if !pdf.document.isLocked { prepareDocument(pdf) }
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

    private func showDocument(_ pdf: OpenedDocument) {
        guard pdf.document.pageCount > 0 else {
            pendingSplit = false
            openError = "“\(pdf.filename)” has no pages to display."
            return
        }
        if isSplitVisible { splitHandle.rememberRatio() }
        let splitAnchor = selectedTab
        prepareDocument(pdf)
        var nextIndex = min(selectedTabIndex + 1, tabs.count)
        if pdf.isPreview, let index = tabs.firstIndex(where: { $0.isPreview }) {
            if tabs[index].hasSaveableChanges || tabs[index].hasUnsubmittedComment {
                tabs[index].isPreview = false
            } else {
                closeTab(tabs[index])
                nextIndex = index
            }
        }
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

    private func prepareDocument(_ pdf: OpenedDocument) {
        pdf.readingState.page = min(max(1, pdf.readingState.page), pdf.document.pageCount)
        pdf.readingState.zoomPercent = min(max(50, pdf.readingState.zoomPercent), 400)
        pdf.readingState.store(for: pdf.recentFile.url)
    }

    @discardableResult
    private func save(_ tab: OpenedDocument, closeAfter: Bool = false) -> Bool {
        if tab.needsImageSaveLocation || tab.requiresRecoverySaveAs {
            saveAs(tab, closeAfter: closeAfter)
            return false
        }
        if closeAfter { closeTab(tab, saveFirst: true); return false }
        Task { @MainActor in
            do { try await tab.saveAsync() }
            catch { saveError = error.localizedDescription }
        }
        return false
    }

    private func saveAs(_ tab: OpenedDocument, closeAfter: Bool = false, emergency: Bool = false) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = tab.capabilities.isImage ? [ImageDocumentIO.packageType] : [.pdf]
        panel.nameFieldStringValue = tab.capabilities.isImage ? (tab.filename as NSString).deletingPathExtension + ".gyrusimage" : tab.filename
        panel.directoryURL = tab.recentFile.url.deletingLastPathComponent()

        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            guard !tabs.contains(where: { $0.id != tab.id && (ImageDocumentIO.sameFile($0.recentFile.url, url) || ImageDocumentIO.sameFile($0.imagePackageURL, url)) }) else {
                saveError = "A document at that location is already open. Choose a different filename."
                return
            }
            if closeAfter { closeTab(tab, savingTo: url); return }
            Task { @MainActor in
                do {
                    try await tab.writeAsync(to: url, emergency: emergency)
                    recordRecent(emergency ? RecentDocument(url: url) : tab.recentFile)
                }
                catch { saveError = error.localizedDescription }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: complete)
        } else {
            panel.begin(completionHandler: complete)
        }
    }

    private func exportImage(_ tab: OpenedDocument, asPDF: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = asPDF ? [.pdf] : [.png]
        panel.nameFieldStringValue = (tab.filename as NSString).deletingPathExtension + (asPDF ? ".pdf" : ".png")
        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            guard !ImageDocumentIO.sameFile(url, tab.sourceImageURL),
                  !tabs.contains(where: { ImageDocumentIO.sameFile($0.recentFile.url, url) || ImageDocumentIO.sameFile($0.imagePackageURL, url) }) else {
                saveError = "Choose a different destination to preserve the original and any open documents."
                return
            }
            Task { @MainActor in
                do { try await tab.exportImageAsync(to: url, asPDF: asPDF) }
                catch { saveError = error.localizedDescription }
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: complete) }
        else { panel.begin(completionHandler: complete) }
    }

    private func recordFolderVisit(_ url: URL) {
        let folder = url.standardizedFileURL
        let folders = recentFolders
        guard folders.first != folder else { return }
        let updated = [folder] + folders.filter { $0 != folder }
        if let data = try? JSONEncoder().encode(Array(updated.prefix(10))) {
            recentFolderData = data
        }
    }

    private func recordRecent(_ file: RecentDocument) {
        recordFolderVisit(file.url.deletingLastPathComponent())
        let newRecentFiles = [file] + recentFiles.filter { $0.id != file.id }
        if let data = try? JSONEncoder().encode(Array(newRecentFiles.prefix(30))) {
            recentPDFData = data
        }
    }

    private func closeTab(_ tab: OpenedDocument, saveFirst: Bool = false, savingTo: URL? = nil) {
        guard !closingTabs.contains(tab.id) else { return }
        closingTabs.insert(tab.id)
        let restriction = tab.beginClosing()
        let activity = BackgroundActivityRegistry.shared.begin("Finishing saves", document: tab.id, blocksEditing: true, priority: 4, cancel: {
            closeTasks[tab.id]?.cancel()
            tab.endClosing(restriction)
            if let token = closeActivities[tab.id] { BackgroundActivityRegistry.shared.end(token) }
        })
        closeActivities[tab.id] = activity
        closeTasks[tab.id] = Task { @MainActor in
            defer {
                tab.endClosing(restriction)
                closingTabs.remove(tab.id); closeTasks.removeValue(forKey: tab.id); closeActivities.removeValue(forKey: tab.id)
                BackgroundActivityRegistry.shared.end(activity)
            }
            do {
                if let savingTo { try await tab.writeAsync(to: savingTo); recordRecent(tab.recentFile) }
                else if saveFirst { try await tab.saveAsync() }
                try Task.checkCancellation()
                try await tab.prepareToClose()
                try Task.checkCancellation()
                removeClosedTab(tab)
            }
            catch is CancellationError {} catch { saveError = error.localizedDescription }
        }
    }

    private func removeClosedTab(_ tab: OpenedDocument) {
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
    static func workspaceFixture(tabs: [OpenedDocument], home: Bool, defaults: UserDefaults, split: Bool = false, sidebars: WorkspaceSidebarState? = nil) -> Self {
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
