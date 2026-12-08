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
                if isHome { Divider() } else { WorkspaceDivider() }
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
        .modifier(WorkspaceScope(enabled: !isHome))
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
                DocumentReader(tab: tab, isActive: isSelected && !isHome,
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
                HStack(spacing: isHome ? 8 : 4) {
                    ForEach(tabs) { tab in
                        DocumentTabButton(
                            tab: tab, isSelected: tab.id == selectedTabID && !isHome,
                            hasMultipleTabs: tabs.count > 1, select: { selectTab(tab) },
                            close: { requestClose(tab) }
                        )
                        .id(tab.id)
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: isHome ? 52 : 40)
            }
            .scrollIndicators(.hidden)
            .accessibilityLabel("Document tabs")
            .onChange(of: selectedTabID, initial: true) { _, selectedID in
                if let selectedID { proxy.scrollTo(selectedID) }
            }
        }
    }

    private func selectTab(_ tab: OpenedPDF) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        selectedTabIndex = index
        showsHome = false
        if tab.document.isLocked { lockedPDF = tab }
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

private struct DocumentTabButton: View {
    let tab: OpenedPDF
    let isSelected: Bool
    let hasMultipleTabs: Bool
    let select: () -> Void
    let close: () -> Void
    @Environment(\.workspaceStyled) private var workspaceStyled
    @State private var isHovered = false

    var body: some View {
        if workspaceStyled {
            WorkspaceDocumentTab(tab: tab, selected: isSelected, select: select, close: close)
        } else {
            legacyTab
        }
    }

    private var legacyTab: some View {
        let showsClose = isSelected || isHovered

        return HStack(spacing: 4) {
            ReaderButton("Close \(tab.filename)", symbol: "xmark", action: close)
                .opacity(showsClose ? 1 : 0)
                .allowsHitTesting(showsClose)
                .accessibilityHidden(!showsClose)

            Button(action: select) {
                HStack(spacing: 5) {
                    Text(tab.filename)
                        .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if tab.hasChanges {
                        Circle()
                            .fill(.secondary)
                            .frame(width: 6, height: 6)
                    }
                }
                .frame(maxWidth: hasMultipleTabs ? 236 : 620, alignment: .leading)
                .padding(.trailing, 10)
                .frame(height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityValue(tab.hasChanges ? "Unsaved changes" : "")
            .accessibilityAction(named: Text("Close Tab"), close)
            .help(tab.filename)
        }
        .padding(.leading, 3)
        .background {
            if isSelected && hasMultipleTabs { RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.12)) }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

// Flat document navigation; elevation and lighting belong to the navigation rail.
private struct WorkspaceDocumentTab: View {
    let tab: OpenedPDF
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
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
    }
}

private struct DocumentReader: View {
    @Bindable var tab: OpenedPDF
    let isActive: Bool
    let folderAccess: FolderAccess
    let favoriteFolders: FavoriteFolders
    let openDocumentURLs: [URL]
    let openFile: (URL) -> Void
    let saveComment: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @GestureState private var sidebarDragLocation: CGPoint?
    @State private var pageJump: PDFPageJump?
    @State private var textSelection: PDFSelection?
    @State private var selectionDismissal: UUID?
    @State private var emphasizedComment: CommentMarker?
    @State private var commentCardFrame: CGRect?
    @State private var commentIndex: [CommentMarker] = []
    @State private var comment: PDFComment?
    @State private var commentPosition: CGRect?
    @State private var commentDraft = ""
    @State private var drawing = PDFDrawingSession()
    @State private var folderNavigation = FolderNavigation()
    @State private var search = DocumentSearch()
    @FocusState private var isSearchFocused: Bool

    private var pageCount: Int { tab.document.pageCount }
    private var searchQuery: Binding<String> {
        Binding(get: { tab.readingState.searchQuery ?? "" }, set: { tab.readingState.searchQuery = $0 })
    }
    private var query: String { searchQuery.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var activeQuery: String? { isActive && tab.readingState.showsSearch ? query : nil }
    private var commentsMode: Bool { !drawing.enabled && tab.readingState.sidebar.isSelected(.comments) }
    private var sidebarAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.16) }
    private var documentFolder: URL { tab.recentFile.url.deletingLastPathComponent() }

    private var displayMode: PDFDisplayMode {
        switch (tab.readingState.showsTwoPages, tab.readingState.scrollsContinuously) {
        case (false, false): .singlePage
        case (false, true): .singlePageContinuous
        case (true, false): .twoUp
        case (true, true): .twoUpContinuous
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ReaderToolbar(pageCount: pageCount, currentPage: tab.readingState.page, zoomPercent: $tab.readingState.zoomPercent,
                          showsTwoPages: $tab.readingState.showsTwoPages, scrollsContinuously: $tab.readingState.scrollsContinuously,
                          showsSearch: $tab.readingState.showsSearch, searchQuery: searchQuery, isSearchFocused: $isSearchFocused,
                          jumpToPage: {
                              drawing.close()
                              pageJump = PDFPageJump(target: .page($0))
                          },
                          rotateLeft: rotationAction(by: -90), rotateRight: rotationAction(by: 90),
                          nextMatch: {
                              if let match = search.adjacent(by: 1) { jumpToMatch(match) }
                          }, annotationTools: annotationTools)
            WorkspaceDivider()
            readerPanes
        }
        .contextMenu { Button(commentsMode ? "Hide Comments" : "View Comments", action: toggleCommentsMode) }
        .onChange(of: tab.annotationRevision) { _, _ in
            drawing.restoreSelection()
            guard case .note(let annotation) = comment?.content else { return }
            if annotation.page == nil {
                if let id = PDFDrawing.read(annotation)?.id, let page = comment?.anchor.regions.first?.page,
                   let replacement = page.annotations.first(where: { PDFDrawing.read($0)?.id == id }),
                   PDFMarkup.commentText(in: replacement) != nil {
                    openComment(.note(replacement, page: page, bounds: replacement.bounds))
                    return
                }
                closeComment()
                return
            }
            if !commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let text = PDFMarkup.commentText(in: annotation) ?? annotation.contents,
               commentDraft != text {
                commentDraft = text
            }
        }
        .onChange(of: isActive) { _, active in
            if !active { drawing.close() }
        }
        .onChange(of: tab.readingState.sidebar) { _, _ in drawing.close() }
        .onChange(of: documentFolder) { _, _ in folderNavigation = FolderNavigation() }
        .task(id: activeQuery) {
            guard let activeQuery else { return }
            await search.run(query: activeQuery, on: tab.searchIndex, pageCount: pageCount)
        }
    }

    private var readerPanes: some View {
        GeometryReader { geometry in
            let sidebarWidth = max(220, geometry.size.width * 0.2)
            let railWidth = ReaderSidebarLayout.railWidth
            let layout = tab.readingState.sidebar
            let showsSidebar = drawing.enabled || layout.isExpanded
            let leadingSidebarWidth = max(sidebarWidth, railWidth + (drawing.enabled ? 246 : 220))
            let dropArea = CGRect(x: railWidth, y: 0, width: leadingSidebarWidth - railWidth,
                                  height: geometry.size.height)
            HStack(spacing: 0) {
                HStack(spacing: 0) {
                    SidebarRail(layout: $tab.readingState.sidebar, drag: { sidebarDrag($0, in: dropArea) },
                                isAnnotating: drawing.enabled, toggleAnnotations: annotationAction,
                                leaveAnnotations: drawing.close)
                    WorkspaceDivider(vertical: true)
                }
                .background(WorkspaceColors(dark: colorScheme == .dark).rail)
                .zIndex(1)
                if showsSidebar {
                    HStack(spacing: 0) {
                        Group {
                            if !isActive {
                                Color.clear
                            } else if drawing.enabled {
                                drawingInspector
                            } else if let bottom = layout.bottom {
                                VSplitView {
                                    sidebarPanel(layout.top)
                                        .frame(minHeight: 128, idealHeight: geometry.size.height / 2,
                                               maxHeight: .infinity)
                                    sidebarPanel(bottom)
                                        .frame(minHeight: 128, idealHeight: geometry.size.height / 2,
                                               maxHeight: .infinity)
                                }
                            } else {
                                sidebarPanel(layout.top)
                            }
                        }
                        .frame(width: max(0, leadingSidebarWidth - railWidth - 1))
                        .modifier(WorkspacePanel())
                        WorkspaceDivider(vertical: true)
                    }
                    .transition(.offset(x: -12).combined(with: .opacity))
                }
                readingPane
                if tab.readingState.showsSearch {
                    HStack(spacing: 0) {
                        WorkspaceDivider(vertical: true)
                        DocumentSearchResults(query: query, search: search, pageCount: pageCount,
                                              select: jumpToMatch)
                            .frame(width: sidebarWidth)
                            .modifier(WorkspacePanel())
                    }
                    .transition(.offset(x: 12).combined(with: .opacity))
                }
            }
            .clipped()
            .overlay(alignment: .bottom) {
                let leadingWidth = showsSidebar ? leadingSidebarWidth : railWidth + 1
                let trailingWidth = tab.readingState.showsSearch ? sidebarWidth + 1 : 0
                selectionToolbar
                    .offset(x: (leadingWidth - trailingWidth) / 2)
            }
            .overlay(alignment: .leading) {
                if let location = sidebarDragLocation, dropArea.contains(location) {
                    sidebarDropTargets(in: dropArea, location: location)
                        .padding(.leading, dropArea.minX)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .coordinateSpace(.named("Reader panes"))
            .animation(sidebarAnimation, value: showsSidebar)
            .animation(sidebarAnimation, value: tab.readingState.showsSearch)
            .animation(sidebarAnimation, value: textSelection != nil)
        }
    }

    @ViewBuilder
    private var drawingInspector: some View {
        let defaultKind = drawing.tool == .select && drawing.selection.isEmpty ? drawing.lastStyleKind : nil
        if let kind = drawing.inspectorKind ?? defaultKind {
            PDFDrawingInspectorHost(content: PDFDrawingInspector(kind: kind, style: drawing.isEditingNoteText ?
                                drawing.textEdit?.drawing.resolvedTextStyle ?? drawing.style(for: .note) : drawing.selection.first?.inspectorStyle ?? drawing.style(for: kind),
                                canArrange: drawing.selectedPage != nil,
                                changeStyle: { changeDrawingStyle($0, kind: kind) },
                                arrange: changeDrawingLayer,
                                duplicate: duplicateDrawingSelection, delete: deleteDrawingSelection,
                                noteLink: drawing.selection.first?.link, changeNoteLink: changeNoteLink,
                                isEditingNoteText: drawing.isEditingNoteText))
                .id(kind)
                .disabled(isCommentDraftOpen || (drawing.textEdit != nil && !drawing.isEditingNoteText))
        } else {
            Text("Choose a drawing tool or select an annotation to edit its style.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(12)
        }
    }

    private var readingPane: some View {
        let searchIsVisible = tab.readingState.showsSearch && isActive
        let currentPage = Binding(
            get: { tab.readingState.page },
            set: { page in
                if isActive { tab.readingState.page = page }
            }
        )
        let canvas = PDFCanvas(document: tab.document, drawingTab: tab, drawingSession: drawing,
                         drawingBlockedByComment: isCommentDraftOpen,
                         zoomPercent: tab.readingState.zoomPercent, displayMode: displayMode,
                         isActive: isActive,
                         layoutRevision: tab.layoutRevision, annotationRevision: tab.annotationRevision,
                         pageJump: pageJump,
                         searchMatches: searchIsVisible ? search.matches : [],
                         selectedMatchID: searchIsVisible ? search.selectedMatch?.id : nil,
                         selectionDismissal: selectionDismissal, commentsMode: commentsMode,
                         toggleComments: toggleCommentsMode,
                         onCommentIndex: { commentIndex = $0 },
                         commentAnchor: comment?.anchor, commentCardFrame: commentCardFrame,
                         emphasizedComment: emphasizedComment,
                         onSelectionChange: updateTextSelection, onCommentOpen: openComment,
                         onClickOutsidePDF: { id in
                             guard comment?.id == id, case .note = comment?.content else { return }
                             closeComment()
                         },
                         onCommentAnchorChange: { commentPosition = $0 }, currentPage: currentPage,
                         initialViewport: tab.readingState.viewport,
                         onViewportChange: { tab.readingState.viewport = $0 })
        return canvas
            .overlay {
                if isActive, drawing.enabled, let edit = drawing.textEdit, let frame = drawing.textFrame {
                    PDFDrawingTextEditor(edit: edit, frame: frame, scale: drawing.textScale,
                                         cancel: closeDrawingTextEditor, save: saveDrawingText, text: $drawing.textDraft)
                        .id(edit.id)
                }
            }
            .overlay {
                if isActive, let comment, let commentPosition {
                    GeometryReader { geometry in
                        PDFCommentCard(comment: comment, anchor: commentPosition, viewport: geometry.size,
                                       submit: { contents, target in
                                           guard let annotation = tab.addPageComment(contents, to: target) else { return }
                                           self.comment = PDFComment(anchor: comment.anchor, content: .note(annotation))
                                           dismissTextSelection()
                                           saveComment()
                                       },
                                       close: closeComment, canEdit: tab.canAnnotate,
                                       updateNote: updateOpenComment,
                                       onFrameChange: { commentCardFrame = $0 }, draft: $commentDraft)
                            .id(comment.id)
                    }
                }
            }
    }

    private var annotationTools: PDFDrawingToolbar? {
        guard isActive, drawing.enabled, tab.canAnnotate else { return nil }
        return PDFDrawingToolbar(session: drawing,
                                 duplicate: duplicateDrawingSelection, delete: deleteDrawingSelection,
                                 addComment: commentOnDrawingSelection,
                                 isDisabled: isCommentDraftOpen || drawing.textEdit != nil)
    }

    @ViewBuilder
    private var selectionToolbar: some View {
        if isActive, !drawing.enabled, comment == nil, let textSelection {
            PDFTextSelectionToolbar(copy: tab.document.allowsCopying ? { copy(textSelection) } : nil,
                                    searchSelection: tab.document.allowsCopying ? { find(textSelection) } : nil,
                                    canAnnotate: tab.canAnnotate,
                                    styles: $tab.readingState.markupStyles,
                                    applyMarkup: { markup, style, dismiss in
                                        tab.addMarkup(markup, style: style, dark: colorScheme == .dark,
                                                      to: textSelection)
                                        if dismiss { dismissTextSelection() }
                                    },
                                    comment: {
                                        guard let selection = textSelection.copy() as? PDFSelection else { return }
                                        openComment(.draft(.text(selection)))
                                    },
                                    erase: tab.canEraseMarkup(in: textSelection) ? {
                                        tab.eraseMarkup(in: textSelection)
                                        dismissTextSelection()
                                    } : nil)
                .padding(.bottom, 18)
                .transition(.opacity)
        }
    }

    private func toggleCommentsMode() {
        let wasAnnotating = drawing.enabled
        drawing.close()
        if !wasAnnotating || !tab.readingState.sidebar.isSelected(.comments) {
            tab.readingState.sidebar.select(.comments)
        }
    }

    private var isCommentDraftOpen: Bool {
        if case .draft = comment?.content { return true }
        return false
    }

    private var annotationAction: (() -> Void)? {
        guard tab.canAnnotate, !drawing.enabled || drawing.textEdit == nil else { return nil }
        return { toggleAnnotations() }
    }

    private func toggleAnnotations() {
        if drawing.enabled {
            drawing.close()
        } else {
            dismissTextSelection()
            drawing.enabled = true
            drawing.choose(.select)
        }
    }

    private func changeDrawingStyle(_ style: PDFDrawing.Style, kind: PDFDrawing.Kind) {
        if drawing.isEditingNoteText {
            drawing.updateNoteTextStyle(style)
            return
        }
        guard let page = drawing.selectedPage, let first = drawing.selection.first else {
            drawing.styles[kind] = style
            return
        }
        let previous = first.inspectorStyle
        let changed = drawing.selection.map { original in
            var next = original
            if previous.color != style.color {
                next.style.color = style.color
                if next.kind == .note { next.textStyle?.color = style.color }
            }
            if previous.opacity != style.opacity { next.style.opacity = style.opacity }
            if previous.width != style.width, original.kind != .text { next.style.width = style.width }
            if previous.fill != style.fill, original.kind.hasFill { next.style.fill = style.fill }
            if previous.customStroke != style.customStroke {
                next.style.customStroke = style.customStroke
                if next.kind == .note { next.textStyle?.customStroke = style.customStroke }
            }
            if previous.customFill != style.customFill, original.kind.hasFill { next.style.customFill = style.customFill }
            if original.kind == kind {
                if previous.strokePattern != style.strokePattern { next.style.strokePattern = style.strokePattern }
                if previous.roughness != style.roughness { next.style.roughness = style.roughness }
                if previous.roundedEdges != style.roundedEdges { next.style.roundedEdges = style.roundedEdges }
                if previous.arrowRoute != style.arrowRoute { next.style.arrowRoute = style.arrowRoute }
                if previous.startArrowhead != style.startArrowhead { next.style.startArrowhead = style.startArrowhead }
                if previous.endArrowhead != style.endArrowhead { next.style.endArrowhead = style.endArrowhead }
                if previous.variablePressure != style.variablePressure { next.style.variablePressure = style.variablePressure }
                if previous.fontFamily != style.fontFamily { next.style.fontFamily = style.fontFamily }
            }
            if original.kind == .text || original.kind == .note {
                if previous.fontSize != style.fontSize { next.style.fontSize = style.fontSize }
                if previous.alignment != style.alignment { next.style.alignment = style.alignment }
            }
            return next
        }
        if tab.editDrawings(on: page, putting: changed) { drawing.select(changed, on: page) }
    }

    private func changeNoteLink(_ link: String?) {
        guard let page = drawing.selectedPage else { return }
        let changed = drawing.selection.map { original in
            var next = original
            if next.kind == .note { next.link = link }
            return next
        }
        if tab.editDrawings(on: page, putting: changed) { drawing.select(changed, on: page) }
    }

    private func changeDrawingLayer(_ direction: PDFDrawingLayer) {
        guard let page = drawing.selectedPage else { return }
        tab.changeDrawingLayer(on: page, selected: Set(drawing.selection.map(\.id)), direction: direction)
    }

    private func duplicateDrawingSelection() {
        guard let page = drawing.selectedPage else { return }
        let duplicates = drawing.makeDuplicates(in: page.bounds(for: .cropBox))
        if tab.editDrawings(on: page, putting: duplicates) { drawing.select(duplicates, on: page) }
        drawing.focusCanvas = UUID()
    }

    private func deleteDrawingSelection() {
        guard let page = drawing.selectedPage else { return }
        if tab.editDrawings(on: page, removing: Set(drawing.selection.map(\.id))) { drawing.select([], on: nil) }
        drawing.focusCanvas = UUID()
    }

    private func commentOnDrawingSelection() {
        guard let page = drawing.selectedPage, drawing.selection.count == 1, let selected = drawing.selection.first,
              let annotation = page.annotations.first(where: { PDFDrawing.read($0)?.id == selected.id }) else { return }
        if PDFMarkup.commentText(in: annotation) != nil {
            openComment(.note(annotation, page: page, bounds: annotation.bounds))
        } else {
            openComment(.draft(.drawing(page, selected.id)))
        }
    }

    private func saveDrawingText(_ text: String) {
        guard let edit = drawing.textEdit else { return }
        var updated = edit.drawing
        updated.text = text
        if updated.kind != .note, edit.isNew || updated.text != edit.drawing.text {
            let bounds = updated.bounds
            let size = updated.inlineTextSize(text, growsHorizontally: edit.isNew)
            updated.points = [CGPoint(x: bounds.minX, y: bounds.maxY - size.height),
                              CGPoint(x: bounds.minX + size.width, y: bounds.maxY)]
        }
        if tab.editDrawings(on: edit.page, putting: [updated]) || updated == edit.drawing {
            drawing.finishPlacement(of: updated.kind)
            if drawing.tool == .select { drawing.select([updated], on: edit.page) }
            closeDrawingTextEditor()
        }
    }

    private func closeDrawingTextEditor() {
        drawing.textEdit = nil
        drawing.textDraft = ""
        drawing.textFrame = nil
        drawing.focusCanvas = UUID()
    }

    private func openComment(_ next: PDFComment) {
        guard isActive else { return }
        if case .draft = comment?.content { return }
        commentPosition = nil
        commentCardFrame = nil
        emphasizedComment = nil
        commentDraft = ""
        if case .note(let annotation) = next.content {
            commentDraft = PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? ""
        }
        comment = next
    }

    private func openCommentMarker(_ marker: CommentMarker) {
        if case .draft = comment?.content { return }
        if case .note(let annotation) = comment?.content, annotation === marker.annotation {
            closeComment()
            return
        }
        pageJump = PDFPageJump(target: .comment(marker.page, marker.bounds))
        openComment(.note(marker.annotation, page: marker.page, bounds: marker.bounds))
        emphasizedComment = marker
    }

    private func updateOpenComment(_ text: String) {
        guard case .note(let annotation) = comment?.content,
              tab.updateComment(annotation, text: text) else { return }
        saveComment()
    }

    private func closeComment() {
        comment = nil
        commentPosition = nil
        commentCardFrame = nil
        emphasizedComment = nil
        commentDraft = ""
        if drawing.enabled { drawing.focusCanvas = UUID() }
    }

    private func updateTextSelection(_ selection: PDFSelection?) {
        if let selection, let text = selection.string,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            textSelection = selection
        } else {
            textSelection = nil
        }
    }

    private func copy(_ selection: PDFSelection) {
        guard tab.document.allowsCopying, let text = selection.string else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func find(_ selection: PDFSelection) {
        guard let text = selection.string else { return }
        searchQuery.wrappedValue = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        tab.readingState.showsSearch = true
        isSearchFocused = true
        dismissTextSelection()
    }

    private func dismissTextSelection() {
        textSelection = nil
        selectionDismissal = UUID()
    }

    @ViewBuilder
    private func sidebarPanel(_ panel: SidebarPanel) -> some View {
        switch panel {
        case .thumbnails:
            ThumbnailSidebar(pageCount: pageCount, currentPage: tab.readingState.page, tab: tab)
        case .outline:
            OutlineSidebar(document: tab.document, currentPage: tab.readingState.page,
                           disclosure: $tab.readingState.outlineDisclosure) {
                pageJump = PDFPageJump(target: .destination($0))
            }
        case .files:
            filesSidebar
        case .comments:
            CommentsSidebar(comments: commentIndex, selected: emphasizedComment, open: openCommentMarker)
        }
    }

    private var filesSidebar: some View {
        FileBrowserSidebar(documentURL: tab.recentFile.url, navigation: $folderNavigation,
                           folderAccess: folderAccess, favorites: favoriteFolders, openDocumentURLs: openDocumentURLs,
                           isSplit: tab.readingState.sidebar.isSplit,
                           toggleSplit: { tab.readingState.sidebar.toggleFilesSplit() }, openFile: openFile)
    }

    private func sidebarDrag(_ panel: SidebarPanel, in dropArea: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("Reader panes"))
            .updating($sidebarDragLocation) { value, location, _ in location = value.location }
            .onEnded { value in
                guard dropArea.contains(value.location) else { return }
                drawing.close()
                tab.readingState.sidebar.place(panel, onTop: value.location.y < dropArea.midY)
            }
    }

    private func sidebarDropTargets(in dropArea: CGRect, location: CGPoint) -> some View {
        VStack(spacing: 0) {
            sidebarDropTarget("Place at Top", active: location.y < dropArea.midY)
            sidebarDropTarget("Place at Bottom", active: location.y >= dropArea.midY)
        }
        .frame(width: dropArea.width, height: dropArea.height)
        .background(.regularMaterial)
    }

    private func sidebarDropTarget(_ title: String, active: Bool) -> some View {
        Text(title)
            .font(.callout.weight(.medium))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .systemTeal).opacity(active ? 0.2 : 0), in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(active ? Color(nsColor: .systemTeal) : .secondary.opacity(0.35),
                                  lineWidth: active ? 2 : 1)
            }
            .padding(3)
    }

    private func jumpToMatch(_ match: PDFSearchMatch) {
        search.select(match)
        pageJump = PDFPageJump(target: .searchMatch(match))
    }

    private func rotationAction(by degrees: Int) -> (() -> Void)? {
        guard tab.canEdit, (1...pageCount).contains(tab.readingState.page) else { return nil }
        return { tab.rotate(page: tab.readingState.page - 1, by: degrees) }
    }
}

private struct ReaderWindowToolbar: ToolbarContent {
    let tab: OpenedPDF
    let goHome: () -> Void
    let save: () -> Void
    let saveAs: () -> Void
    let openPDF: () -> Void

    private func undoEdit() {
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView {
            text.undoManager?.undo()
        } else {
            tab.undo()
        }
    }

    private func redoEdit() {
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView {
            text.undoManager?.redo()
        } else {
            tab.redo()
        }
    }

    var body: some ToolbarContent {
        let undo: (() -> Void)? = tab.canUndo ? { undoEdit() } : nil
        let redo: (() -> Void)? = tab.canRedo ? { redoEdit() } : nil

        ToolbarItem(placement: .navigation) {
            ReaderButton("Home", symbol: "house", action: goHome)
                .help("Home")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton("Save", symbol: "square.and.arrow.down", action: tab.hasChanges ? save : nil)
                .help("Save")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton("Save As", symbol: "doc.badge.plus", action: saveAs)
                .help("Save As")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton("Undo", symbol: "arrow.uturn.backward", action: undo)
                .keyboardShortcut("z", modifiers: .command)
                .help("Undo (⌘Z)")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton("Redo", symbol: "arrow.uturn.forward", action: redo)
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .help("Redo (⇧⌘Z)")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .principal) {
            HStack(spacing: 6) {
                Text(tab.filename)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if tab.hasChanges {
                    Circle().fill(.secondary).frame(width: 5, height: 5)
                        .accessibilityLabel("Unsaved changes")
                }
            }
            .frame(maxWidth: 320)
            .help(tab.filename)
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 4) {
                ReaderButton("Open PDF", symbol: "plus", action: openPDF)
                    .help("Open PDF")
            }
        }
        .sharedBackgroundVisibility(.hidden)
    }

}

private struct ReaderToolbar: View {
    let pageCount: Int
    let currentPage: Int
    @Binding var zoomPercent: Int
    @Binding var showsTwoPages: Bool
    @Binding var scrollsContinuously: Bool
    @Binding var showsSearch: Bool
    @Binding var searchQuery: String
    @FocusState.Binding var isSearchFocused: Bool
    let jumpToPage: (Int) -> Void
    let rotateLeft: (() -> Void)?
    let rotateRight: (() -> Void)?
    let nextMatch: () -> Void
    let annotationTools: PDFDrawingToolbar?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let zoomLevels = [50, 75, 100, 125, 150, 200, 300, 400]

    var body: some View {
        if let annotationTools {
            ViewThatFits(in: .horizontal) {
                controls(annotationTools: annotationTools)
                VStack(alignment: .leading, spacing: 0) {
                    controls(annotationTools: nil)
                    annotationTools
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
        } else {
            controls(annotationTools: nil)
        }
    }

    private func controls(annotationTools: PDFDrawingToolbar?) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("Page")
                ReaderNumberField(label: "Page number", value: currentPage, range: 1...pageCount,
                                  width: max(26, CGFloat(String(pageCount).count) * 9 + 12),
                                  apply: jumpToPage)
                Text("of \(pageCount)")
            }

            separator
            ReaderButton("Rotate Left", symbol: "rotate.left", action: rotateLeft)
            ReaderButton("Rotate Right", symbol: "rotate.right", action: rotateRight)

            separator
            ReaderButton("Single Page", symbol: "doc.text", isSelected: !showsTwoPages) {
                showsTwoPages = false
            }
            .help("Single Page")
            ReaderButton("Two Pages", symbol: "rectangle.split.2x1", isSelected: showsTwoPages) {
                showsTwoPages = true
            }
            .help("Two Pages")
            ReaderButton("Continuous Scrolling", symbol: "rectangle.split.1x2", isSelected: scrollsContinuously) {
                scrollsContinuously.toggle()
            }
            .help(scrollsContinuously ? "Turn off continuous scrolling" : "Turn on continuous scrolling")

            if let annotationTools {
                separator
                annotationTools
            }

            Spacer(minLength: 12)
            searchControl
            separator
            ReaderButton("Zoom Out", symbol: "minus.circle",
                         action: zoomAction(to: zoomLevels.last { $0 < zoomPercent }))
            ReaderButton("Zoom In", symbol: "plus.circle",
                         action: zoomAction(to: zoomLevels.first { $0 > zoomPercent }))
            HStack(spacing: 3) {
                zoomMenu
                ReaderNumberField(label: "Zoom percentage", value: zoomPercent, range: 50...400,
                                  width: 40, acceptsPercentSign: true,
                                  apply: { zoomPercent = $0 })
                Text("%")
                    .accessibilityHidden(true)
            }
            .fixedSize()
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16)
        .frame(height: 48)
        .modifier(WorkspacePanel())
    }

    private var searchControl: some View {
        HStack(spacing: 0) {
            ReaderButton("Find in This PDF", symbol: "magnifyingglass") {
                if showsSearch {
                    isSearchFocused = true
                } else {
                    showsSearch = true
                }
            }
            .keyboardShortcut("f", modifiers: .command)
            .help("Find in This PDF")

            if showsSearch {
                TextField("Find in This PDF", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .frame(width: 174)
                    .onSubmit(nextMatch)
                    .onExitCommand { showsSearch = false }
                    .task {
                        await Task.yield()
                        if !Task.isCancelled { isSearchFocused = true }
                    }
                ReaderButton("Close Search", symbol: "xmark") { showsSearch = false }
            }
        }
        .padding(.horizontal, showsSearch ? 2 : 0)
        .frame(height: 32)
        .modifier(ReaderFieldBackground(isVisible: showsSearch))
        .modifier(WorkspaceFocus(focused: isSearchFocused && showsSearch))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showsSearch)
    }

    private var separator: some View {
        Divider()
            .frame(height: 20)
            .padding(.horizontal, 4)
    }

    private var zoomMenu: some View {
        Menu {
            ForEach(zoomLevels, id: \.self) { level in
                Button {
                    zoomPercent = level
                } label: {
                    if level == zoomPercent {
                        Label("\(level)%", systemImage: "checkmark")
                    } else {
                        Text("\(level)%")
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 24, height: 28)
                .modifier(ReaderButtonBackground())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Zoom presets")
    }

    private func zoomAction(to level: Int?) -> (() -> Void)? {
        guard let level else { return nil }
        return { zoomPercent = level }
    }

}

private struct ReaderNumberField: View {
    let label: String
    let value: Int
    let range: ClosedRange<Int>
    let width: CGFloat
    var acceptsPercentSign = false
    let apply: (Int) -> Void
    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(label, text: $draft)
            .textFieldStyle(.plain)
            .monospacedDigit()
            .multilineTextAlignment(.center)
            .focused($isFocused)
            .frame(width: width)
            .frame(height: 26)
            .modifier(ReaderFieldBackground())
            .modifier(WorkspaceFocus(focused: isFocused))
            .onChange(of: value, initial: true) { oldValue, value in
                if !isFocused || draft == String(oldValue) { draft = String(value) }
            }
            .onChange(of: isFocused) { _, focused in
                if !focused { draft = String(value) }
            }
            .onSubmit {
                var input = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if acceptsPercentSign && input.hasSuffix("%") {
                    input = String(input.dropLast()).trimmingCharacters(in: .whitespaces)
                }
                if let number = Int(input) {
                    apply(min(max(number, range.lowerBound), range.upperBound))
                }
                draft = String(value)
                isFocused = false
            }
            .onExitCommand {
                draft = String(value)
                isFocused = false
            }
    }
}

private struct ReaderFieldBackground: ViewModifier {
    var isVisible = true
    @Environment(\.workspaceStyled) private var workspaceStyled

    func body(content: Content) -> some View {
        content
            .background {
                if isVisible {
                    if workspaceStyled { WorkspaceSurface(kind: .field, radius: 8) }
                    else { RoundedRectangle(cornerRadius: 4).fill(.quaternary.opacity(0.25)) }
                }
            }
            .overlay {
                if isVisible && !workspaceStyled {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.quaternary)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct ReaderButton: View {
    @Environment(\.workspaceStyled) private var workspaceStyled
    let title: String
    let symbol: String
    let isSelected: Bool
    let selectionColor: Color
    let action: (() -> Void)?

    init(_ title: String, symbol: String, isSelected: Bool = false, selectionColor: Color = .primary,
         action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.isSelected = isSelected
        self.selectionColor = selectionColor
        self.action = action
    }

    var body: some View {
        Button {
            action?()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .padding(.horizontal, 5)
                .frame(minWidth: workspaceStyled ? 32 : 28, minHeight: workspaceStyled ? 32 : 28)
                .symbolRenderingMode(.monochrome)
                .fixedSize()
        }
        .buttonStyle(ReaderButtonStyle(isSelected: isSelected, selectionColor: selectionColor))
        .foregroundStyle(action == nil ? .secondary : .primary)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(action == nil)
    }
}

struct ReaderButtonStyle: ButtonStyle {
    let isSelected: Bool
    var selectionColor: Color = .primary
    var showsHover = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(ReaderButtonBackground(isSelected: isSelected, isPressed: configuration.isPressed,
                                             selectionColor: selectionColor, showsHover: showsHover))
    }
}

struct ReaderButtonBackground: ViewModifier {
    var isSelected = false
    var isPressed = false
    var selectionColor: Color = .primary
    var showsHover = true
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @Environment(\.workspaceStyled) private var workspaceStyled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background {
                if workspaceStyled {
                    let colors = WorkspaceColors(dark: scheme == .dark)
                    if isSelected {
                        WorkspaceSurface()
                            .overlay {
                                if selectionColor != .primary {
                                    RoundedRectangle(cornerRadius: 6).fill(colors.accent.opacity(0.12))
                                }
                            }
                            .allowsHitTesting(false)
                    } else {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(colors.text.opacity(isEnabled && (isPressed || (showsHover && isHovered)) ? (isPressed ? 0.08 : 0.04) : 0))
                    }
                } else {
                    RoundedRectangle(cornerRadius: 5)
                        .fill((isSelected ? selectionColor : .primary).opacity(backgroundOpacity))
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .animation(workspaceStyled && !reduceMotion ? .easeOut(duration: isSelected ? 0.16 : 0.12) : nil, value: isHovered)
            .animation(workspaceStyled && !reduceMotion ? .easeOut(duration: 0.16) : nil, value: isSelected)
    }

    private var backgroundOpacity: Double {
        if isEnabled && ((showsHover && isHovered) || isPressed) {
            return isSelected || isPressed ? 0.22 : 0.10
        }
        return isSelected ? 0.15 : 0
    }
}

enum SidebarPanel: String, CaseIterable, Codable {
    case thumbnails = "Thumbnails"
    case outline = "Outline"
    case files = "Files"
    case comments = "Comments"

    var symbol: String {
        switch self {
        case .thumbnails: "square.grid.2x2"
        case .outline: "list.bullet.indent"
        case .files: "folder"
        case .comments: "bubble.left"
        }
    }
}

struct ReaderSidebarLayout: Codable, Equatable {
    static let railWidth: CGFloat = 46
    private(set) var top: SidebarPanel = .thumbnails
    private(set) var bottom: SidebarPanel?
    private(set) var isExpanded = true

    var isSplit: Bool { bottom != nil }

    func isSelected(_ panel: SidebarPanel) -> Bool {
        isExpanded && contains(panel)
    }

    mutating func select(_ panel: SidebarPanel) {
        if contains(panel) {
            isExpanded.toggle()
        } else {
            top = panel
            bottom = nil
            isExpanded = true
        }
    }

    mutating func place(_ panel: SidebarPanel, onTop: Bool) {
        let other: SidebarPanel?
        if contains(panel) {
            other = top == panel ? bottom : top
        } else {
            other = onTop ? (bottom ?? top) : top
        }
        if let other {
            top = onTop ? panel : other
            bottom = onTop ? other : panel
        }
        isExpanded = true
    }

    mutating func toggleFilesSplit() {
        if isSplit {
            top = .files
            bottom = nil
            isExpanded = true
        } else if top == .files {
            place(.thumbnails, onTop: true)
        } else {
            place(.files, onTop: false)
        }
    }

    private func contains(_ panel: SidebarPanel) -> Bool {
        top == panel || bottom == panel
    }

    init() {}

    private enum CodingKeys: String, CodingKey {
        case top, bottom, isExpanded
        case selection, documentPanel, isSplit
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let savedTop = try values.decodeIfPresent(SidebarPanel.self, forKey: .top) {
            top = savedTop
            bottom = try values.decodeIfPresent(SidebarPanel.self, forKey: .bottom)
            isExpanded = try values.decodeIfPresent(Bool.self, forKey: .isExpanded) ?? true
        } else {
            let selection = try values.decodeIfPresent(SidebarPanel.self, forKey: .selection)
            let document = try values.decodeIfPresent(SidebarPanel.self, forKey: .documentPanel) ?? .thumbnails
            let split = try values.decodeIfPresent(Bool.self, forKey: .isSplit) ?? false
            top = split ? document : (selection ?? document)
            bottom = split ? .files : nil
            isExpanded = selection != nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(top, forKey: .top)
        try values.encodeIfPresent(bottom, forKey: .bottom)
        try values.encode(isExpanded, forKey: .isExpanded)
    }
}

private struct SidebarRail<PanelDrag: Gesture>: View {
    @Binding var layout: ReaderSidebarLayout
    let drag: (SidebarPanel) -> PanelDrag
    let isAnnotating: Bool
    let toggleAnnotations: (() -> Void)?
    let leaveAnnotations: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            ForEach(SidebarPanel.allCases, id: \.self) { panel in
                button(for: panel)
                    .highPriorityGesture(drag(panel))
                    .contextMenu {
                        Button("Place at Top") { place(panel, onTop: true) }
                        Button("Place at Bottom") { place(panel, onTop: false) }
                        if panel == .files {
                            Button(layout.isSplit ? "Unsplit Sidebar" : "Split Sidebar") {
                                leaveAnnotations()
                                layout.toggleFilesSplit()
                            }
                        }
                    }
                    .accessibilityAction(named: Text("Place at Top")) { place(panel, onTop: true) }
                    .accessibilityAction(named: Text("Place at Bottom")) { place(panel, onTop: false) }
                    .help(!isAnnotating && layout.isSelected(panel) ? "Hide \(panel.rawValue)" : "Show \(panel.rawValue)")
            }
            Divider().frame(width: 24)
            ReaderButton("Annotate", symbol: "pencil.and.outline", isSelected: false,
                         selectionColor: Color(nsColor: .systemTeal), action: toggleAnnotations)
                .modifier(WorkspaceRailSelection(selected: isAnnotating))
                .accessibilityAddTraits(isAnnotating ? .isSelected : [])
                .help(isAnnotating ? "Hide Annotation Tools" : "Annotate")
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .frame(width: ReaderSidebarLayout.railWidth)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar views")
    }

    private func place(_ panel: SidebarPanel, onTop: Bool) {
        leaveAnnotations()
        layout.place(panel, onTop: onTop)
    }

    private func button(for panel: SidebarPanel) -> some View {
        let isSelected = !isAnnotating && layout.isSelected(panel)
        return Button {
            leaveAnnotations()
            if !isAnnotating || !layout.isSelected(panel) { layout.select(panel) }
        } label: {
            Image(systemName: panel.symbol)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .frame(width: 34, height: 36)
        }
        .buttonStyle(ReaderButtonStyle(isSelected: false))
        .modifier(WorkspaceRailSelection(selected: isSelected))
        .accessibilityLabel(panel.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ThumbnailSidebar: View {
    let pageCount: Int
    let currentPage: Int
    let tab: OpenedPDF
    private let selectionColor = Color(nsColor: .systemTeal)

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                ForEach(0..<pageCount, id: \.self) { index in
                    thumbnail(index + 1)
                }
            }
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background { SidebarScrollbarStyle() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Page thumbnails")
    }

    private func thumbnail(_ page: Int) -> some View {
        let isSelected = page == currentPage

        return VStack(spacing: 5) {
            Group {
                if let pdfPage = tab.document.page(at: page - 1) {
                    Image(nsImage: tab.thumbnail(for: pdfPage, size: CGSize(width: 192, height: 248)))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 96, height: 124)
                } else {
                    Image(systemName: "doc")
                        .frame(width: 96, height: 124)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(isSelected ? selectionColor : .black.opacity(0.12),
                                  lineWidth: isSelected ? 2 : 1)
            }

            Text("\(page)")
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(page)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct SidebarScrollbarStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> ScrollViewProbe {
        ScrollViewProbe()
    }

    func updateNSView(_ nsView: ScrollViewProbe, context: Context) {}

    final class ScrollViewProbe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let scrollView = enclosingScrollView else { return }
            scrollView.scrollerStyle = .overlay
            scrollView.verticalScroller?.controlSize = .small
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
