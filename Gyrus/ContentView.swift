import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var tabs: [OpenedPDF] = []
    @State private var selectedTabIndex = 0
    @State private var lockedPDF: OpenedPDF?
    @State private var showsFilePicker = false
    @State private var openError: String?
    @State private var saveError: String?
    @State private var showsHome = true
    @State private var tabToClose: OpenedPDF?
    @State private var folderAccess = FolderAccess()
    @AppStorage("recentPDFs") private var recentPDFData = Data()

    private var selectedTab: OpenedPDF? {
        tabs.indices.contains(selectedTabIndex) ? tabs[selectedTabIndex] : nil
    }

    private var selectedTabID: UUID? { selectedTab?.id }
    private var isHome: Bool { showsHome || tabs.isEmpty }

    private var recentFiles: [RecentPDF] {
        (try? JSONDecoder().decode([RecentPDF].self, from: recentPDFData)) ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            if !tabs.isEmpty {
                documentBar
                Divider()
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
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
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
                showPDF(pdf)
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
    }

    private var documentReaders: some View {
        ZStack {
            ForEach(tabs) { tab in
                let isSelected = tab.id == selectedTabID
                DocumentReader(tab: tab, isActive: isSelected && !isHome,
                               folderAccess: folderAccess, openFile: { openPDF(.success($0)) },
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
                HStack(spacing: 8) {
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
                .frame(height: 52)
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
                selectedTabIndex = index
                showsHome = false
                return
            }
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard let document = PDFDocument(data: data) else {
                openError = "“\(url.lastPathComponent)” could not be read as a PDF."
                return
            }

            let previousState = previousURL.flatMap { PDFReadingState.load(for: $0) }
            let readingState = PDFReadingState.load(for: url) ?? previousState ??
                PDFReadingState(sidebar: selectedTab?.readingState.sidebar ?? ReaderSidebarLayout())
            let pdf = OpenedPDF(recentFile: RecentPDF(url: url), document: document, data: data, url: url,
                                readingState: readingState)
            if document.isLocked {
                lockedPDF = pdf
            } else {
                showPDF(pdf)
            }
        } catch {
            openError = error.localizedDescription
        }
    }

    private func showPDF(_ pdf: OpenedPDF) {
        guard pdf.document.pageCount > 0 else {
            openError = "“\(pdf.filename)” has no pages to display."
            return
        }
        pdf.readingState.page = min(max(1, pdf.readingState.page), pdf.document.pageCount)
        pdf.readingState.zoomPercent = min(max(50, pdf.readingState.zoomPercent), 400)
        pdf.readingState.store(for: pdf.recentFile.url)
        let nextIndex = min(selectedTabIndex + 1, tabs.count)
        tabs.insert(pdf, at: nextIndex)
        selectedTabIndex = nextIndex
        showsHome = false
        recordRecent(pdf.recentFile)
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
    @State private var isHovered = false

    var body: some View {
        let showsClose = isSelected || isHovered

        HStack(spacing: 4) {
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
        .background(isSelected && hasMultipleTabs ? Color.primary.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

private struct DocumentReader: View {
    @Bindable var tab: OpenedPDF
    let isActive: Bool
    let folderAccess: FolderAccess
    let openFile: (URL) -> Void
    let saveComment: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @GestureState private var filesDragLocation: CGPoint?
    @State private var pageJump: PDFPageJump?
    @State private var textSelection: PDFSelection?
    @State private var selectionDismissal: UUID?
    @State private var commentsMode = false
    @State private var showCommentTabs = false
    @State private var emphasizedComment: CommentMarker?
    @FocusState private var commentFocus: CommentControlFocus?
    @State private var commentMarkers: [CommentMarker] = []
    @State private var lastCommentActivity = ContinuousClock.now
    @Environment(\.appearsActive) private var windowIsActive
    @State private var comment: PDFComment?
    @State private var commentPosition: CGRect?
    @State private var commentDraft = ""
    @State private var folderNavigation = FolderNavigation()
    @State private var searchQuery = ""
    @State private var search = DocumentSearch()
    @FocusState private var isSearchFocused: Bool

    private var pageCount: Int { tab.document.pageCount }
    private var query: String { searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var activeQuery: String? { isActive && tab.readingState.showsSearch ? query : nil }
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
                          showsSearch: $tab.readingState.showsSearch, searchQuery: $searchQuery, isSearchFocused: $isSearchFocused,
                          jumpToPage: { pageJump = PDFPageJump(target: .page($0)) },
                          rotateLeft: rotationAction(by: -90), rotateRight: rotationAction(by: 90),
                          nextMatch: {
                              if let match = search.adjacent(by: 1) { jumpToMatch(match) }
                          })
            Divider()
            GeometryReader { geometry in
                let sidebarWidth = geometry.size.width * 0.2
                let railWidth = ReaderSidebarLayout.railWidth
                let dropArea = CGRect(x: railWidth, y: 0, width: sidebarWidth - railWidth,
                                      height: geometry.size.height)
                HStack(spacing: 0) {
                    HStack(spacing: 0) {
                        SidebarRail(layout: $tab.readingState.sidebar, filesDrag: filesDrag(in: dropArea),
                                    commentsMode: commentsMode, toggleComments: toggleCommentsMode,
                                    commentFocus: $commentFocus)
                        Divider()
                    }
                    .background(Color(nsColor: .controlBackgroundColor))
                    .zIndex(1)
                    if let selection = tab.readingState.sidebar.selection {
                        HStack(spacing: 0) {
                            Group {
                                if !isActive {
                                    Color.clear
                                } else if tab.readingState.sidebar.isSplit {
                                    VSplitView {
                                        documentSidebar(tab.readingState.sidebar.documentPanel)
                                            .frame(minHeight: 128, idealHeight: geometry.size.height / 2,
                                                   maxHeight: .infinity)
                                        filesSidebar
                                            .frame(minHeight: 160, idealHeight: geometry.size.height / 2,
                                                   maxHeight: .infinity)
                                    }
                                } else if selection == .files {
                                    filesSidebar
                                } else {
                                    documentSidebar(selection)
                                }
                            }
                            .frame(width: max(0, sidebarWidth - railWidth - 1))
                            Divider()
                        }
                        .transition(.offset(x: -12).combined(with: .opacity))
                    }
                    if commentsMode {
                        CommentGutter(markers: showCommentTabs && isActive && windowIsActive ? commentMarkers : [],
                                      open: { marker in
                                          if case .draft = comment?.content { return }
                                          openComment(.note(marker.annotation, page: marker.page, bounds: marker.bounds))
                                          emphasizedComment = marker
                                          recordCommentActivity()
                                      }, focus: $commentFocus)
                    }
                    readingPane
                    if tab.readingState.showsSearch {
                        HStack(spacing: 0) {
                            Divider()
                            DocumentSearchResults(query: query, search: search, pageCount: pageCount,
                                                  select: jumpToMatch)
                                .frame(width: sidebarWidth)
                        }
                        .transition(.offset(x: 12).combined(with: .opacity))
                    }
                }
                .clipped()
                .overlay(alignment: .bottom) {
                    let leadingWidth = (tab.readingState.sidebar.selection == nil ? railWidth + 1 : sidebarWidth) +
                        (commentsMode ? CommentGutter.width : 0)
                    let trailingWidth = tab.readingState.showsSearch ? sidebarWidth + 1 : 0
                    selectionToolbar
                        .offset(x: (leadingWidth - trailingWidth) / 2)
                }
                .overlay(alignment: .leading) {
                    if let location = filesDragLocation, dropArea.contains(location), !tab.readingState.sidebar.isSplit {
                        Label("Drop to Split Sidebar", systemImage: "rectangle.split.1x2")
                            .font(.callout.weight(.medium))
                            .multilineTextAlignment(.center)
                            .padding(8)
                            .frame(width: dropArea.width, height: dropArea.height)
                            .background(.regularMaterial)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(Color(nsColor: .systemTeal), lineWidth: 2)
                            }
                            .padding(.leading, dropArea.minX)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .coordinateSpace(.named("Reader panes"))
                .animation(sidebarAnimation, value: tab.readingState.sidebar.selection != nil)
                .animation(sidebarAnimation, value: tab.readingState.showsSearch)
                .animation(sidebarAnimation, value: textSelection != nil)
            }
        }
        .contextMenu { Button(commentsMode ? "Hide Comments" : "View Comments", action: toggleCommentsMode) }
        .background {
            if commentsMode && isActive && windowIsActive {
                CommentActivityMonitor(activity: recordCommentActivity)
            }
        }
        .onChange(of: commentsMode && isActive && windowIsActive) { _, active in
            if active { recordCommentActivity() } else { showCommentTabs = false }
        }
        .task(id: showCommentTabs && commentsMode && isActive && windowIsActive) {
            guard showCommentTabs, commentsMode, isActive, windowIsActive else { return }
            while !Task.isCancelled {
                do {
                    try await ContinuousClock().sleep(until: lastCommentActivity.advanced(by: .seconds(3)))
                } catch { return }
                if ContinuousClock.now >= lastCommentActivity.advanced(by: .seconds(3)) {
                    if case .marker = commentFocus { commentFocus = .rail }
                    showCommentTabs = false
                    return
                }
            }
        }
        .onChange(of: tab.annotationRevision) { _, _ in
            guard case .note(let annotation) = comment?.content else { return }
            if annotation.page == nil {
                closeComment()
                return
            }
            if !commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let text = PDFMarkup.commentText(in: annotation) ?? annotation.contents,
               commentDraft != text {
                commentDraft = text
            }
        }
        .onChange(of: documentFolder) { _, _ in folderNavigation = FolderNavigation() }
        .task(id: activeQuery) {
            guard let activeQuery else { return }
            await search.run(query: activeQuery, on: tab.searchIndex, pageCount: pageCount)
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
        return PDFCanvas(document: tab.document, zoomPercent: tab.readingState.zoomPercent, displayMode: displayMode,
                         isActive: isActive,
                         layoutRevision: tab.layoutRevision, annotationRevision: tab.annotationRevision,
                         pageJump: pageJump,
                         searchMatches: searchIsVisible ? search.matches : [],
                         selectedMatchID: searchIsVisible ? search.selectedMatch?.id : nil,
                         selectionDismissal: selectionDismissal, commentsMode: commentsMode,
                         toggleComments: toggleCommentsMode, onCommentMarkers: { commentMarkers = $0 },
                         commentAnchor: comment?.anchor, emphasizedComment: emphasizedComment,
                         onSelectionChange: updateTextSelection, onCommentOpen: openComment,
                         onCommentAnchorChange: { commentPosition = $0 }, currentPage: currentPage)
            .overlay {
                if isActive, let comment, let commentPosition {
                    GeometryReader { geometry in
                        PDFCommentCard(comment: comment, anchor: commentPosition, viewport: geometry.size,
                                       submit: { contents, selection in
                                           guard let annotation = tab.addComment(contents, to: selection) else { return }
                                           self.comment = PDFComment(anchor: comment.anchor, content: .note(annotation))
                                           dismissTextSelection()
                                           saveComment()
                                       },
                                       close: closeComment, canEdit: tab.canAnnotate,
                                       updateNote: updateOpenComment, draft: $commentDraft)
                            .id(comment.id)
                    }
                }
            }
    }

    @ViewBuilder
    private var selectionToolbar: some View {
        if isActive, comment == nil, let textSelection {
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
                                        openComment(.draft(selection))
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
        commentsMode.toggle()
        if commentsMode { recordCommentActivity() } else { showCommentTabs = false }
    }

    private func recordCommentActivity() {
        lastCommentActivity = .now
        if !showCommentTabs { showCommentTabs = true }
    }

    private func openComment(_ next: PDFComment) {
        guard isActive else { return }
        if case .draft = comment?.content { return }
        commentPosition = nil
        emphasizedComment = nil
        commentDraft = ""
        if case .note(let annotation) = next.content {
            commentDraft = PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? ""
        }
        comment = next
    }

    private func updateOpenComment(_ text: String) {
        guard case .note(let annotation) = comment?.content,
              tab.updateComment(annotation, text: text) else { return }
        saveComment()
    }

    private func closeComment() {
        comment = nil
        commentPosition = nil
        emphasizedComment = nil
        commentDraft = ""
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
        searchQuery = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        tab.readingState.showsSearch = true
        isSearchFocused = true
        dismissTextSelection()
    }

    private func dismissTextSelection() {
        textSelection = nil
        selectionDismissal = UUID()
    }

    @ViewBuilder
    private func documentSidebar(_ panel: SidebarPanel) -> some View {
        switch panel {
        case .thumbnails:
            ThumbnailSidebar(pageCount: pageCount, currentPage: tab.readingState.page, document: tab.document)
        case .outline:
            OutlineSidebar(document: tab.document, disclosure: $tab.readingState.outlineDisclosure) {
                pageJump = PDFPageJump(target: .destination($0))
            }
        case .files:
            EmptyView()
        }
    }

    private var filesSidebar: some View {
        FileBrowserSidebar(documentURL: tab.recentFile.url, navigation: $folderNavigation,
                           folderAccess: folderAccess, isSplit: tab.readingState.sidebar.isSplit,
                           toggleSplit: { tab.readingState.sidebar.toggleSplit() }, openFile: openFile)
    }

    private func filesDrag(in dropArea: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("Reader panes"))
            .updating($filesDragLocation) { value, location, _ in location = value.location }
            .onEnded { value in
                if dropArea.contains(value.location), !tab.readingState.sidebar.isSplit {
                    tab.readingState.sidebar.toggleSplit()
                }
            }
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

    var body: some ToolbarContent {
        let undo: (() -> Void)? = tab.canUndo ? { tab.undo() } : nil
        let redo: (() -> Void)? = tab.canRedo ? { tab.redo() } : nil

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
                .keyboardShortcut("z", modifiers: .control)
                .help("Undo (⌃Z)")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton("Redo", symbol: "arrow.uturn.forward", action: redo)
                .help("Redo")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .principal) {
            HStack(spacing: 4) {
                ReaderButton("Document Privacy", symbol: "shield.lefthalf.filled")

                ZStack(alignment: .trailing) {
                    HStack(spacing: 5) {
                        Image(systemName: "lock.fill")
                            .accessibilityHidden(true)
                        Text("Gyrus")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)

                    ReaderButton("Reload Document", symbol: "arrow.clockwise")
                        .padding(.trailing, 3)
                }
                .frame(width: 472, height: 28)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 4) {
                ReaderButton("Open PDF", symbol: "plus", action: openPDF)
                    .help("Open PDF")
                ReaderButton("Show All Tabs", symbol: "square.on.square")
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let zoomLevels = [50, 75, 100, 125, 150, 200, 300, 400]

    var body: some View {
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

    func body(content: Content) -> some View {
        content
            .background {
                if isVisible {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.quaternary.opacity(0.25))
                }
            }
            .overlay {
                if isVisible {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.quaternary)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct ReaderButton: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: (() -> Void)?

    init(_ title: String, symbol: String, isSelected: Bool = false, action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.isSelected = isSelected
        self.action = action
    }

    var body: some View {
        Button {
            action?()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .padding(.horizontal, 5)
                .frame(minWidth: 28, minHeight: 28)
                .fixedSize()
        }
        .buttonStyle(ReaderButtonStyle(isSelected: isSelected))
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

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 5)
                    .fill((isSelected ? selectionColor : .primary).opacity(backgroundOpacity))
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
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

    var symbol: String {
        switch self {
        case .thumbnails: "square.grid.2x2"
        case .outline: "list.bullet.indent"
        case .files: "folder"
        }
    }
}

struct ReaderSidebarLayout: Codable, Equatable {
    static let railWidth: CGFloat = 46
    private(set) var selection: SidebarPanel? = .thumbnails
    private(set) var documentPanel: SidebarPanel = .thumbnails
    private(set) var isSplit = false

    func isSelected(_ panel: SidebarPanel) -> Bool {
        selection == panel || (isSplit && panel == .files)
    }

    mutating func select(_ panel: SidebarPanel) {
        if panel != .files { documentPanel = panel }
        if isSplit {
            if panel == .files {
                toggleSplit()
            } else {
                selection = panel
            }
        } else {
            selection = selection == panel ? nil : panel
        }
    }

    mutating func toggleSplit() {
        isSplit.toggle()
        selection = isSplit ? documentPanel : .files
    }
}

private struct SidebarRail<FilesDrag: Gesture>: View {
    @Binding var layout: ReaderSidebarLayout
    let filesDrag: FilesDrag
    let commentsMode: Bool
    let toggleComments: () -> Void
    @FocusState.Binding var commentFocus: CommentControlFocus?

    var body: some View {
        VStack(spacing: 6) {
            ForEach(SidebarPanel.allCases, id: \.self) { panel in
                if panel == .files {
                    button(for: panel)
                        .highPriorityGesture(filesDrag)
                        .contextMenu {
                            Button(splitActionTitle) { layout.toggleSplit() }
                            Button(commentsMode ? "Hide Comments" : "View Comments", action: toggleComments)
                        }
                        .accessibilityAction(named: Text(splitActionTitle)) { layout.toggleSplit() }
                        .help(layout.isSplit ? splitActionTitle : "Files · Drag into the sidebar to split")
                } else {
                    button(for: panel)
                        .help(layout.isSelected(panel) && !layout.isSplit ? "Hide \(panel.rawValue)" :
                                                                          "Show \(panel.rawValue)")
                }
            }
            ReaderButton("Comments", symbol: "bubble.left", isSelected: commentsMode, action: toggleComments)
                .focused($commentFocus, equals: .rail)
                .help(commentsMode ? "Hide Comments" : "View Comments")
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .frame(width: ReaderSidebarLayout.railWidth)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar views")
    }

    private var splitActionTitle: String { layout.isSplit ? "Unsplit Sidebar" : "Split Sidebar" }

    private func button(for panel: SidebarPanel) -> some View {
        let isSelected = layout.isSelected(panel)
        return Button {
            layout.select(panel)
        } label: {
            Image(systemName: panel.symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .frame(width: 34, height: 36)
        }
        .buttonStyle(ReaderButtonStyle(isSelected: isSelected, selectionColor: Color(nsColor: .systemTeal)))
        .accessibilityLabel(panel.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ThumbnailSidebar: View {
    let pageCount: Int
    let currentPage: Int
    let document: PDFDocument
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
                if let pdfPage = document.page(at: page - 1) {
                    Image(nsImage: pdfPage.thumbnail(of: CGSize(width: 192, height: 248), for: .cropBox))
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

private struct OutlineSidebar: View {
    let document: PDFDocument
    @Binding var disclosure: [IndexPath: Bool]
    let navigate: (PDFDestination) -> Void

    var body: some View {
        let entries = document.outlineRoot.map { OutlineEntry.children(of: $0, path: IndexPath()) } ?? []

        if entries.isEmpty {
            Text("No document outline")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        OutlineRow(entry: entry, disclosure: $disclosure, navigate: navigate)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { SidebarScrollbarStyle() }
            }
            .accessibilityLabel("Document outline")
        }
    }

    private struct OutlineEntry: Identifiable {
        let id: IndexPath
        let outline: PDFOutline

        var title: String { outline.label ?? "Untitled" }
        var hasChildren: Bool { outline.numberOfChildren > 0 }
        var destination: PDFDestination? {
            guard let destination = outline.destination, destination.page != nil else { return nil }
            return destination
        }

        static func children(of outline: PDFOutline, path: IndexPath) -> [Self] {
            (0..<outline.numberOfChildren).compactMap { index in
                guard let child = outline.child(at: index) else { return nil }
                return Self(id: path.appending(index), outline: child)
            }
        }
    }

    private struct OutlineRow: View {
        let entry: OutlineEntry
        @Binding var disclosure: [IndexPath: Bool]
        let navigate: (PDFDestination) -> Void

        private var isExpanded: Bool { disclosure[entry.id] ?? entry.outline.isOpen }

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 2) {
                    if entry.hasChildren {
                        Button(action: toggle) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 18, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isExpanded ? "Collapse \(entry.title)" : "Expand \(entry.title)")
                    } else {
                        Color.clear
                            .frame(width: 18, height: 24)
                            .accessibilityHidden(true)
                    }

                    if let destination = entry.destination {
                        Button { navigate(destination) } label: { title }
                            .buttonStyle(.plain)
                    } else if entry.hasChildren {
                        Button(action: toggle) { title }
                            .buttonStyle(.plain)
                    } else {
                        title.foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, CGFloat(min(entry.id.count - 1, 6)) * 12)

                if isExpanded {
                    ForEach(OutlineEntry.children(of: entry.outline, path: entry.id)) { child in
                        OutlineRow(entry: child, disclosure: $disclosure, navigate: navigate)
                    }
                }
            }
        }

        private var title: some View {
            Text(entry.title)
                .font(.callout)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
        }

        private func toggle() {
            disclosure[entry.id] = !isExpanded
        }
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
