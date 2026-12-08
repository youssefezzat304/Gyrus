import AppKit
import PDFKit
import SwiftUI

struct WorkspaceView: View {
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
                         zoomPercent: tab.readingState.zoomPercent,
                         onZoomChange: { tab.readingState.zoomPercent = $0 }, displayMode: displayMode,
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
            ThumbnailSidebar(pageCount: pageCount, currentPage: tab.readingState.page, tab: tab) {
                pageJump = PDFPageJump(target: .page($0))
            }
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

struct ReaderWindowToolbar: ToolbarContent {
    let tab: OpenedPDF
    let goHome: () -> Void
    let goBack: (() -> Void)?
    let goForward: (() -> Void)?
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
            HStack(spacing: 4) {
                HStack(spacing: 0) {
                    ReaderButton("Previous Document", symbol: "arrow.left", action: goBack)
                        .help("Previous Document")
                    ReaderButton("Next Document", symbol: "arrow.right", action: goForward)
                        .help("Next Document")
                }
                ZStack {
                    HStack(spacing: 5) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10))
                            .accessibilityHidden(true)
                        Text("Gyrus")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        ReaderButton("Reload Document", symbol: "arrow.clockwise")
                            .help("Reload Document")
                    }
                }
                .frame(width: 472, height: 32)
                .background { WorkspaceSurface(kind: .field, radius: 6) }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Gyrus document bar")
            }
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
    let navigate: (Int) -> Void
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

        return Button { navigate(page) } label: {
            VStack(spacing: 5) {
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
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(page)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

