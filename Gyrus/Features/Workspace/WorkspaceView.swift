import AppKit
import PDFKit
import SwiftUI

struct WorkspaceView: View {
    @Bindable var tab: OpenedDocument
    let isActive: Bool
    let folderAccess: FolderAccess
    let favoriteFolders: FavoriteFolders
    let openDocumentURLs: [URL]
    let recentFolders: [URL]
    let recordFolderVisit: (URL) -> Void
    let openFile: (URL) -> Void
    let openBrowserFile: (URL, Bool) -> Void
    let saveAfterComment: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(SettingsKey.textSelectionMenu) private var showsTextSelectionMenu = true
    @AppStorage(SettingsKey.textSelectionToolbar) private var showsTextSelectionToolbar = true
    @GestureState private var sidebarDragLocation: CGPoint?
    @Bindable var runtime: WorkspaceRuntime
    @Bindable var sidebars: WorkspaceSidebarState
    let overlayRegions: WorkspaceOverlayRegions
    var paneContent: AnyView? = nil
    var canvasOnly = false
    var openSplit: () -> Void = {}
    var closeSplit: (() -> Void)? = nil
    var exportImage: ((Bool) -> Void)? = nil
    @FocusState private var isSearchFocused: Bool

    private var pageCount: Int { tab.document.pageCount }
    private var searchQuery: Binding<String> {
        Binding(get: { tab.readingState.searchQuery ?? "" }, set: { tab.readingState.searchQuery = $0 })
    }
    private var query: String { searchQuery.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var activeQuery: String? { !canvasOnly && isActive && tab.capabilities.sourceText && sidebars.showsSearch ? query : nil }
    private var commentsMode: Bool { !runtime.drawing.enabled && sidebars.layout.isSelected(.comments) }
    private var sidebarAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.16) }
    private var documentFolder: URL { tab.recentFile.url.deletingLastPathComponent() }

    private var displayMode: PDFDisplayMode {
        guard tab.capabilities.paginated else { return .singlePage }
        return switch (tab.readingState.showsTwoPages, tab.readingState.scrollsContinuously) {
        case (false, false): .singlePage
        case (false, true): .singlePageContinuous
        case (true, false): .twoUp
        case (true, true): .twoUpContinuous
        }
    }

    var body: some View {
        Group {
            if canvasOnly { readingPane } else {
                VStack(spacing: 0) {
                    ReaderToolbar(capabilities: tab.capabilities, pageCount: pageCount, currentPage: tab.readingState.page,
                                  bookmarkedPages: $tab.readingState.bookmarkedPages, zoomPercent: $tab.readingState.zoomPercent,
                                  showsTwoPages: $tab.readingState.showsTwoPages, scrollsContinuously: $tab.readingState.scrollsContinuously,
                                  showsSearch: $sidebars.showsSearch, searchQuery: searchQuery, isSearchFocused: $isSearchFocused,
                                  jumpToPage: {
                                      runtime.drawing.close()
                                      runtime.pageJump = PDFPageJump(target: .page($0))
                                  },
                                  rotateLeft: rotationAction(by: -90), rotateRight: rotationAction(by: 90),
                                  nextMatch: {
                                      if let match = runtime.search.adjacent(by: 1) { jumpToMatch(match) }
                                  }, signatureAction: tab.canAnnotate && !isCommentDraftOpen ? { png in
                                      tab.finishDrawingText()
                                      closeComment()
                                      dismissTextSelection()
                                      runtime.drawing.choose(.select)
                                      runtime.drawing.enabled = true
                                      runtime.drawing.select([], on: nil)
                                      runtime.drawing.pendingSignature = png
                                  } : nil, annotationTools: annotationTools, openSplit: openSplit, closeSplit: closeSplit)
                    WorkspaceDivider()
                    readerPanes
                }
            }
        }
        .contextMenu {
            Button(commentsMode ? "Hide Comments" : "View Comments", action: toggleCommentsMode)
            if let exportImage {
                Button("Export Annotated Image…") { exportImage(false) }
                Button("Export PDF…") { exportImage(true) }
            }
            if let closeSplit { Button("Return to Single View", systemImage: "rectangle", action: closeSplit) }
        }
        .onChange(of: tab.hasChanges) { _, hasChanges in
            if hasChanges { tab.isPreview = false }
        }
        .onChange(of: tab.annotationRevision) { _, _ in
            guard canvasOnly else { return }
            runtime.drawing.restoreSelection()
            guard case .note(let annotation) = runtime.comment?.content else { return }
            if annotation.page == nil {
                if let id = PDFDrawing.read(annotation)?.id, let page = runtime.comment?.anchor.regions.first?.page,
                   let replacement = page.annotations.first(where: { PDFDrawing.read($0)?.id == id }),
                   PDFMarkup.commentText(in: replacement) != nil {
                    openComment(.note(replacement, page: page, bounds: replacement.bounds))
                    return
                }
                closeComment()
                return
            }
        }
        .onChange(of: isActive) { _, active in
            if !active {
                runtime.textSelectionMenuAnchor = nil
                runtime.drawing.colorPreview = []
                runtime.drawing.colorPreviewTextStyle = nil
            }
        }
        .onChange(of: sidebars.layout) { _, _ in
            if canvasOnly { runtime.drawing.close() }
        }
        .onChange(of: documentFolder) { _, _ in
            if canvasOnly { runtime.folderNavigation = FolderNavigation() }
        }
        .task(id: "\(ObjectIdentifier(tab.document))-\(activeQuery ?? "")") {
            guard let activeQuery else { return }
            await runtime.search.run(query: activeQuery, on: tab.searchIndex, pageCount: pageCount)
        }
    }

    private var readerPanes: some View {
        GeometryReader { geometry in
            let sidebarWidth = max(220, geometry.size.width * 0.2)
            let railWidth = ReaderSidebarLayout.railWidth
            let layout = sidebars.layout
            let showsSidebar = runtime.drawing.enabled || layout.isExpanded
            let leadingSidebarWidth = max(sidebarWidth, railWidth + (runtime.drawing.enabled ? 246 : 220))
            let inset: CGFloat = 10
            let dropArea = CGRect(x: railWidth + inset, y: inset,
                                  width: leadingSidebarWidth - railWidth,
                                  height: max(0, geometry.size.height - inset * 2))
            ZStack {
                Group { if let paneContent { paneContent } else { readingPane } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(DocumentFileDrop(open: openFile))
            }
            .overlay(alignment: .leading) {
                HStack(spacing: 0) {
                    HStack(spacing: 0) {
                        SidebarRail(supportsOutline: tab.capabilities.outline, layout: $sidebars.layout, drag: { sidebarDrag($0, in: dropArea) },
                                    isAnnotating: runtime.drawing.enabled, toggleAnnotations: annotationAction,
                                    leaveAnnotations: runtime.drawing.close)
                        if showsSidebar { WorkspaceDivider(vertical: true) }
                    }
                    .zIndex(1)
                    if showsSidebar {
                        Group {
                            if !isActive {
                                Color.clear
                            } else if runtime.drawing.enabled {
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
                        .transition(.offset(x: -12).combined(with: .opacity))
                    }
                }
                .modifier(WorkspaceFloatingSidebar())
                .background(OverlayRegionAnchor(regions: overlayRegions))
                .padding(inset)
            }
            .overlay(alignment: .trailing) {
                if sidebars.showsSearch {
                    Group {
                        if tab.capabilities.sourceText {
                            DocumentSearchResults(query: query, search: runtime.search, pageCount: pageCount, select: jumpToMatch)
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Search Results").font(.headline)
                                Text("Text search is unavailable for images. Image text recognition is not supported yet.").foregroundStyle(.secondary)
                                Spacer()
                            }.padding()
                        }
                    }
                        .frame(width: sidebarWidth)
                        .modifier(WorkspaceFloatingSidebar())
                        .background(OverlayRegionAnchor(regions: overlayRegions))
                        .padding(inset)
                        .transition(.offset(x: 12).combined(with: .opacity))
                }
            }
            .background(Color(nsColor: WorkspaceColors(dark: colorScheme == .dark).canvas))
            .clipped()
            .overlay(alignment: .bottom) {
                if runtime.drawing.pendingSignature != nil {
                    Text("Click the page to place your signature · Esc to cancel")
                        .font(.callout).padding(12)
                        .background { WorkspaceSurface(kind: .floating, radius: 10) }
                        .padding(.bottom, 16).allowsHitTesting(false)
                } else if showsTextSelectionToolbar {
                    selectionToolbar
                }
            }
            .overlay(alignment: .leading) {
                if let location = sidebarDragLocation, dropArea.contains(location) {
                    sidebarDropTargets(in: dropArea, location: location)
                        .padding(.leading, dropArea.minX)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if showsTextSelectionMenu, let selection = actionableTextSelection, let anchor = runtime.textSelectionMenuAnchor {
                    let frame = geometry.frame(in: .named("workspaceWindow"))
                    PDFTextSelectionMenuLayout(anchor: anchor.offsetBy(dx: -frame.minX, dy: -frame.minY)) {
                        PDFTextSelectionMenu(actions: selectionActions(for: selection), styles: $tab.readingState.markupStyles,
                                             overlayRegions: overlayRegions, dismiss: { runtime.textSelectionMenuAnchor = nil })
                    }
                }
            }
            .coordinateSpace(.named("Reader panes"))
            .animation(sidebarAnimation, value: showsSidebar)
            .animation(sidebarAnimation, value: sidebars.showsSearch)
            .animation(sidebarAnimation, value: runtime.textSelection != nil)
        }
    }

    @ViewBuilder
    private var drawingInspector: some View {
        if runtime.drawing.tool == .hand ||
            (runtime.drawing.tool == .select && runtime.drawing.selection.isEmpty && runtime.drawing.textEdit == nil) {
            VStack(alignment: .leading, spacing: 0) {
                Text(runtime.drawing.tool == .hand ? "Hand Tool" : "Pointer Tool")
                    .font(.headline)
                    .padding(12)
                WorkspaceDivider()
                Text(runtime.drawing.tool == .hand ?
                     "Drag the page to move around the document without selecting or changing annotations." :
                     "Click an annotation to select it. Drag to move it, or use its corner handles to resize it. Drag an empty area to select multiple annotations.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let kind = runtime.drawing.inspectorKind {
            PDFDrawingInspectorHost(content: PDFDrawingInspector(kind: kind, style: runtime.drawing.isEditingNoteText ?
                                runtime.drawing.textEdit?.drawing.resolvedTextStyle ?? runtime.drawing.style(for: .note) : runtime.drawing.selection.first?.inspectorStyle ?? runtime.drawing.style(for: kind),
                                canArrange: runtime.drawing.selectedPage != nil,
                                changeStyle: { changeDrawingStyle($0, kind: kind) },
                                previewStyle: { changeDrawingStyle($0, kind: kind, preview: true) },
                                cancelPreview: { runtime.drawing.colorPreview = []; runtime.drawing.colorPreviewTextStyle = nil },
                                arrange: changeDrawingLayer,
                                duplicate: duplicateDrawingSelection, delete: deleteDrawingSelection,
                                noteLink: runtime.drawing.selection.first?.link, changeNoteLink: changeNoteLink,
                                isEditingNoteText: runtime.drawing.isEditingNoteText))
                .id("\(kind)-\(runtime.drawing.selection.map(\.id))-\(runtime.drawing.previewCancellation)")
                .disabled(!tab.canModify || isCommentDraftOpen || (runtime.drawing.textEdit != nil && !runtime.drawing.isEditingNoteText))
        } else {
            Text("Choose a drawing tool or select an annotation to edit its style.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(12)
        }
    }

    private var readingPane: some View {
        let searchIsVisible = tab.capabilities.sourceText && sidebars.showsSearch && isActive
        let currentPage = Binding(
            get: { tab.readingState.page },
            set: { page in
                tab.readingState.page = page
            }
        )
        let canvas = PDFCanvas(document: tab.document, drawingTab: tab, drawingSession: runtime.drawing,
                         drawingBlockedByComment: isCommentDraftOpen,
                         zoomPercent: tab.readingState.zoomPercent,
                         onZoomChange: { tab.readingState.zoomPercent = $0 }, displayMode: displayMode,
                         isActive: isActive, overlayRegions: overlayRegions,
                         layoutRevision: tab.layoutRevision, annotationRevision: tab.annotationRevision,
                         pageJump: runtime.pageJump,
                         searchMatches: searchIsVisible ? runtime.search.matches : [],
                         selectedMatchID: searchIsVisible ? runtime.search.selectedMatch?.id : nil,
                         selectionDismissal: runtime.selectionDismissal, showsTextSelectionMenu: showsTextSelectionMenu,
                         commentsMode: commentsMode,
                         toggleComments: toggleCommentsMode,
                         onCommentIndex: { runtime.commentIndex = $0 },
                         commentAnchor: runtime.comment?.anchor, commentCardFrame: runtime.commentCardFrame,
                         emphasizedComment: runtime.emphasizedComment,
                         onSelectionChange: updateTextSelection,
                         onSelectionMenuAnchorChange: { runtime.textSelectionMenuAnchor = $0 },
                         onCommentOpen: openComment,
                         onClickOutsidePDF: { id in
                             guard runtime.comment?.id == id, case .note = runtime.comment?.content else { return }
                             finishComment()
                         },
                         onCommentAnchorChange: { runtime.commentPosition = $0 }, currentPage: currentPage,
                         initialViewport: tab.readingState.viewport,
                         onViewportChange: { tab.readingState.viewport = $0 })
        return canvas
            .overlay {
                if isActive, runtime.drawing.enabled, let edit = runtime.drawing.textEdit, let frame = runtime.drawing.textFrame {
                    PDFDrawingTextEditor(edit: previewedTextEdit(edit), frame: frame, scale: runtime.drawing.textScale,
                                         cancel: { if runtime.drawing.textEdit?.id == edit.id { closeDrawingTextEditor() } },
                                         save: { if runtime.drawing.textEdit?.id == edit.id { saveDrawingText($0) } }, text: $runtime.drawing.textDraft)
                        .id(edit.id)
                }
            }
            .overlay {
                if isActive, let comment = runtime.comment, let commentPosition = runtime.commentPosition {
                    GeometryReader { geometry in
                        PDFCommentCard(comment: comment, anchor: commentPosition, viewport: geometry.size,
                                       submit: { contents, target in
                                           guard let annotation = tab.addPageComment(contents, to: target) else { return }
                                           runtime.commentDraft = contents
                                           runtime.comment = PDFComment(anchor: comment.anchor, content: .note(annotation))
                                           dismissTextSelection()
                                           saveAfterComment()
                                       },
                                       close: finishComment, canEdit: tab.canEditCommentDraft,
                                       writingFile: tab.writingFile, saveStatus: commentSaveStatus,
                                       deleteNote: { annotation in
                                           guard case .note(let current) = runtime.comment?.content, current === annotation,
                                                 tab.deleteComment(annotation) else { return }
                                           closeComment()
                                       },
                                       onFrameChange: { runtime.commentCardFrame = $0 }, reference: pageReference, draft: commentTextBinding)
                            .id(comment.id)
                    }
                }
            }
    }

    private var annotationTools: PDFDrawingToolbar? {
        guard isActive, runtime.drawing.enabled, tab.canAnnotate else { return nil }
        return PDFDrawingToolbar(session: runtime.drawing,
                                 duplicate: duplicateDrawingSelection, delete: deleteDrawingSelection,
                                 addComment: commentOnDrawingSelection,
                                 isDisabled: isCommentDraftOpen || runtime.drawing.textEdit != nil)
    }

    @ViewBuilder
    private var selectionToolbar: some View {
        if let selection = actionableTextSelection {
            PDFTextSelectionToolbar(actions: selectionActions(for: selection),
                                   styles: $tab.readingState.markupStyles,
                                   overlayRegions: overlayRegions)
                .padding(.bottom, 18)
                .transition(.opacity)
        }
    }

    private var actionableTextSelection: PDFSelection? {
        guard isActive, !runtime.drawing.enabled, runtime.comment == nil else { return nil }
        return runtime.textSelection
    }

    private func selectionActions(for selection: PDFSelection) -> PDFTextSelectionActions {
        PDFTextSelectionActions(copy: tab.document.allowsCopying ? { copy(selection) } : nil,
                                searchSelection: tab.document.allowsCopying ? { find(selection) } : nil,
                                canAnnotate: tab.canAnnotate,
                                applyMarkup: { markup, style, dismiss in
                                    tab.addMarkup(markup, style: style, dark: colorScheme == .dark, to: selection)
                                    if dismiss { dismissTextSelection() }
                                },
                                comment: {
                                    guard let copy = selection.copy() as? PDFSelection else { return }
                                    openComment(.draft(.text(copy)))
                                },
                                erase: tab.canEraseMarkup(in: selection) ? {
                                    tab.eraseMarkup(in: selection)
                                    dismissTextSelection()
                                } : nil)
    }

    private func toggleCommentsMode() {
        let wasAnnotating = runtime.drawing.enabled
        runtime.drawing.close()
        if !wasAnnotating || !sidebars.layout.isSelected(.comments) {
            sidebars.layout.select(.comments)
        }
    }

    private var isCommentDraftOpen: Bool {
        if case .draft = runtime.comment?.content { return true }
        return tab.hasUnsubmittedComment
    }

    private var annotationAction: (() -> Void)? {
        guard tab.canAnnotate, !runtime.drawing.enabled || runtime.drawing.textEdit == nil else { return nil }
        return { toggleAnnotations() }
    }

    private func toggleAnnotations() {
        if runtime.drawing.enabled {
            runtime.drawing.close()
        } else {
            dismissTextSelection()
            runtime.drawing.enabled = true
            runtime.drawing.choose(.select)
        }
    }

    private func changeDrawingStyle(_ style: PDFDrawing.Style, kind: PDFDrawing.Kind, preview: Bool = false) {
        if runtime.drawing.isEditingNoteText {
            if preview { runtime.drawing.colorPreviewTextStyle = style }
            else { runtime.drawing.colorPreviewTextStyle = nil; runtime.drawing.updateNoteTextStyle(style) }
            return
        }
        guard let page = runtime.drawing.selectedPage, let first = runtime.drawing.selection.first else {
            if !preview { runtime.drawing.styles[kind] = style }
            return
        }
        let previous = first.inspectorStyle
        let changed = runtime.drawing.selection.map { original in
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
        if preview {
            runtime.drawing.colorPreview = changed
        } else {
            runtime.drawing.colorPreview = []
            if tab.editDrawings(on: page, putting: changed, title: "Change Annotation Style") { runtime.drawing.select(changed, on: page) }
        }
    }

    private func changeNoteLink(_ link: String?) {
        guard let page = runtime.drawing.selectedPage else { return }
        let changed = runtime.drawing.selection.map { original in
            var next = original
            if next.kind == .note { next.link = link }
            return next
        }
        if tab.editDrawings(on: page, putting: changed, title: "Edit Note Link") { runtime.drawing.select(changed, on: page) }
    }

    private func changeDrawingLayer(_ direction: PDFDrawingLayer) {
        guard let page = runtime.drawing.selectedPage else { return }
        tab.changeDrawingLayer(on: page, selected: Set(runtime.drawing.selection.map(\.id)), direction: direction)
    }

    private func duplicateDrawingSelection() {
        guard let page = runtime.drawing.selectedPage else { return }
        let duplicates = runtime.drawing.makeDuplicates(in: page.bounds(for: .cropBox))
        if tab.editDrawings(on: page, putting: duplicates, title: "Duplicate Annotations") { runtime.drawing.select(duplicates, on: page) }
        runtime.drawing.focusCanvas = UUID()
    }

    private func deleteDrawingSelection() {
        guard let page = runtime.drawing.selectedPage else { return }
        if tab.editDrawings(on: page, removing: Set(runtime.drawing.selection.map(\.id))) { runtime.drawing.select([], on: nil) }
        runtime.drawing.focusCanvas = UUID()
    }

    private func commentOnDrawingSelection() {
        guard let page = runtime.drawing.selectedPage, runtime.drawing.selection.count == 1, let selected = runtime.drawing.selection.first,
              let annotation = page.annotations.first(where: { PDFDrawing.read($0)?.id == selected.id }) else { return }
        if PDFMarkup.commentText(in: annotation) != nil {
            openComment(.note(annotation, page: page, bounds: annotation.bounds))
        } else {
            openComment(.draft(.drawing(page, selected.id)))
        }
    }

    private func previewedTextEdit(_ edit: PDFDrawingSession.TextEdit) -> PDFDrawingSession.TextEdit {
        var preview = edit
        if let style = runtime.drawing.colorPreviewTextStyle { preview.drawing.textStyle = style }
        return preview
    }

    private func saveDrawingText(_ text: String) {
        guard runtime.drawing.textEdit != nil else { return }
        runtime.drawing.textDraft = text
        tab.finishDrawingText()
    }

    private func closeDrawingTextEditor() { runtime.drawing.cancelTextEdit() }

    private var pageReference: MarkdownReference? {
        guard tab.capabilities.paginated, pageCount > 0 else { return nil }
        let page = tab.readingState.page
        return MarkdownReference(current: page, count: pageCount, source: { "[Page \($0)](gyrus://page/\($0))" }) { url in
            guard url.scheme == "gyrus", url.host == "page", let number = Int(url.lastPathComponent),
                  number > 0, number <= pageCount else { return false }
            runtime.pageJump = PDFPageJump(target: .page(number))
            return true
        }
    }

    private func openComment(_ next: PDFComment) {
        guard isActive, !tab.hasUnsubmittedComment else { return }
        if case .draft = runtime.comment?.content { return }
        runtime.textSelectionMenuAnchor = nil
        runtime.commentPosition = nil
        runtime.commentCardFrame = nil
        runtime.emphasizedComment = nil
        runtime.commentDraft = ""
        if case .note(let annotation) = next.content {
            runtime.commentDraft = PDFMarkup.commentText(in: annotation) ?? annotation.contents ?? ""
        }
        runtime.comment = next
    }

    private func openCommentMarker(_ marker: CommentMarker) {
        guard !tab.hasUnsubmittedComment else { return }
        if case .draft = runtime.comment?.content { return }
        if case .note(let annotation) = runtime.comment?.content, annotation === marker.annotation {
            closeComment()
            return
        }
        runtime.pageJump = PDFPageJump(target: .comment(marker.page, marker.bounds))
        openComment(.note(marker.annotation, page: marker.page, bounds: marker.bounds))
        runtime.emphasizedComment = marker
    }

    private var commentSaveStatus: String {
        if runtime.commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Empty" }
        if tab.writingFile { return "Saving…" }
        if tab.hasUnsubmittedComment { return runtime.commentAutosave == nil ? "Unsaved" : "Saving…" }
        return tab.hasCommittedChanges ? "Unsaved" : "Saved"
    }

    private var commentTextBinding: Binding<String> {
        Binding(get: { runtime.commentDraft }, set: { text in
            runtime.commentDraft = text
            guard case .note = runtime.comment?.content else { return }
            scheduleCommentSave(closeAfter: false)
        })
    }

    private func scheduleCommentSave(closeAfter: Bool) {
        runtime.commentAutosave?.cancel()
        guard let id = runtime.comment?.id else { return }
        runtime.commentAutosave = Task { @MainActor in
            do {
                if !closeAfter { try await Task.sleep(for: .milliseconds(500)) }
                // A write locks the PDF revision, but typing may continue in the draft.
                while tab.writingFile { try await Task.sleep(for: .milliseconds(100)) }
            } catch { return }
            guard !Task.isCancelled, runtime.comment?.id == id else { return }
            runtime.commentAutosave = nil
            commitCommentEdit(closeAfter: closeAfter)
        }
    }

    private func finishComment() {
        if tab.writingFile && tab.hasUnsubmittedComment {
            scheduleCommentSave(closeAfter: true)
        } else {
            commitCommentEdit(closeAfter: true)
        }
    }

    private func commitCommentEdit(closeAfter: Bool) {
        if case .note(let annotation) = runtime.comment?.content, tab.hasUnsubmittedComment,
           !runtime.commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard tab.updateComment(annotation, text: runtime.commentDraft, session: runtime.comment?.id) else { return }
            saveAfterComment()
        }
        if closeAfter { closeComment() }
    }

    private func closeComment() {
        runtime.commentAutosave?.cancel()
        runtime.commentAutosave = nil
        runtime.comment = nil
        runtime.commentPosition = nil
        runtime.commentCardFrame = nil
        runtime.emphasizedComment = nil
        runtime.commentDraft = ""
        if runtime.drawing.enabled { runtime.drawing.focusCanvas = UUID() }
    }

    private func updateTextSelection(_ selection: PDFSelection?) {
        if tab.capabilities.sourceText, let selection, let text = selection.string,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            runtime.textSelection = selection
        } else {
            runtime.textSelection = nil
            runtime.textSelectionMenuAnchor = nil
        }
    }

    private func copy(_ selection: PDFSelection) {
        guard tab.document.allowsCopying, let text = selection.string else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func find(_ selection: PDFSelection) {
        guard tab.capabilities.sourceText else { return }
        guard let text = selection.string else { return }
        searchQuery.wrappedValue = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        sidebars.showsSearch = true
        isSearchFocused = true
        dismissTextSelection()
    }

    private func dismissTextSelection() {
        runtime.textSelection = nil
        runtime.textSelectionMenuAnchor = nil
        runtime.selectionDismissal = UUID()
    }

    @ViewBuilder
    private func sidebarPanel(_ panel: SidebarPanel) -> some View {
        switch panel {
        case .thumbnails:
            ThumbnailSidebar(pageCount: pageCount, currentPage: tab.readingState.page, tab: tab) {
                runtime.pageJump = PDFPageJump(target: .page($0))
            }
        case .outline:
            if !tab.capabilities.outline {
                VStack(spacing: 12) {
                    Text("Outline").font(.headline)
                    Text("Outline is available for PDFs.").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            OutlineSidebar(document: tab.document, currentPage: tab.readingState.page,
                           disclosure: $tab.readingState.outlineDisclosure) {
                runtime.pageJump = PDFPageJump(target: .destination($0))
            }
            }
        case .files:
            filesSidebar
        case .history:
            HistorySidebar(tab: tab)
        case .comments:
            CommentsSidebar(comments: runtime.commentIndex, selected: runtime.emphasizedComment, open: openCommentMarker)
        }
    }

    private var filesSidebar: some View {
        FileBrowserSidebar(documentURL: tab.recentFile.url, navigation: $runtime.folderNavigation,
                           folderAccess: folderAccess, favorites: favoriteFolders, openDocumentURLs: openDocumentURLs,
                           recentFolders: recentFolders, recordFolderVisit: recordFolderVisit,
                           isSplit: sidebars.layout.isSplit,
                           toggleSplit: { sidebars.layout.toggleFilesSplit() }, openFile: openBrowserFile)
    }

    private func sidebarDrag(_ panel: SidebarPanel, in dropArea: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("Reader panes"))
            .updating($sidebarDragLocation) { value, location, _ in location = value.location }
            .onEnded { value in
                guard dropArea.contains(value.location), panel != .outline || tab.capabilities.outline else { return }
                runtime.drawing.close()
                sidebars.layout.place(panel, onTop: value.location.y < dropArea.midY)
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
        runtime.search.select(match)
        runtime.pageJump = PDFPageJump(target: .searchMatch(match))
    }

    private func rotationAction(by degrees: Int) -> (() -> Void)? {
        guard tab.canEdit, (1...pageCount).contains(tab.readingState.page) else { return nil }
        return { tab.rotate(page: tab.readingState.page - 1, by: degrees) }
    }
}

struct ReaderWindowToolbar: ToolbarContent {
    let tab: OpenedDocument
    let goHome: () -> Void
    let goBack: (() -> Void)?
    let goForward: (() -> Void)?
    let refreshPDFs: (() -> Void)?
    let save: () -> Void
    let saveAs: () -> Void
    var exportImage: ((Bool) -> Void)? = nil
    let openDocument: () -> Void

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
        let editor = NSApp.keyWindow?.firstResponder as? NSTextView
        let undo: (() -> Void)? = (editor?.undoManager?.canUndo ?? tab.canUndo) ? { undoEdit() } : nil
        let redo: (() -> Void)? = (editor?.undoManager?.canRedo ?? tab.canRedo) ? { redoEdit() } : nil

        ToolbarItem(placement: .navigation) {
            ReaderButton("Home", symbol: "house", action: goHome)
                .help("Home")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton("Save", symbol: "square.and.arrow.down", action: tab.canSave ? save : nil)
                .help("Save")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton("Save As", symbol: "doc.badge.plus", action: tab.canSaveAs ? saveAs : nil)
                .help("Save As")
                .contextMenu {
                    if let exportImage {
                        Button("Export Annotated Image…") { exportImage(false) }
                        Button("Export PDF…") { exportImage(true) }
                    }
                }
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton(CommandShortcut.undo.title, symbol: "arrow.uturn.backward", action: undo)
                .help("\(CommandShortcut.undo.title) (\(CommandShortcut.undo.reference.keys))")
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            ReaderButton(CommandShortcut.redo.title, symbol: "arrow.uturn.forward", action: redo)
                .help("\(CommandShortcut.redo.title) (\(CommandShortcut.redo.reference.keys))")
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
                        ReaderButton("Refresh Open PDFs", symbol: "arrow.clockwise",
                                     circularHighlightSize: 24, action: refreshPDFs)
                            .help("Refresh Open PDFs")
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
                ReaderButton("Open File", symbol: "plus", action: openDocument)
                    .help("Open File")
            }
        }
        .sharedBackgroundVisibility(.hidden)
    }

}

private struct ReaderToolbar: View {
    let capabilities: DocumentCapabilities
    let pageCount: Int
    let currentPage: Int
    @Binding var bookmarkedPages: Set<Int>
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
    let signatureAction: ((Data) -> Void)?
    let annotationTools: PDFDrawingToolbar?
    let openSplit: () -> Void
    let closeSplit: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let zoomLevels = PDFReadingState.zoomLevels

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
            ReaderButton("Previous Page", symbol: "chevron.left",
                         action: capabilities.paginated && currentPage > 1 ? { jumpToPage(currentPage - 1) } : nil)
                .help("Previous Page")
            HStack(spacing: 6) {
                Text("Page")
                ReaderNumberField(label: "Page number", value: currentPage, range: 1...pageCount,
                                  width: max(26, CGFloat(String(pageCount).count) * 9 + 12),
                                  apply: jumpToPage)
                Text("of \(pageCount)")
            }
            .disabled(!capabilities.paginated)
            .opacity(capabilities.paginated ? 1 : 0.4)
            .help(capabilities.paginated ? "Page navigation" : "Images have one page")

            ReaderButton("Next Page", symbol: "chevron.right",
                         action: capabilities.paginated && currentPage < pageCount ? { jumpToPage(currentPage + 1) } : nil)
                .help("Next Page")

            bookmarkButton

            separator
            ReaderButton("Rotate Left", symbol: "rotate.left", action: rotateLeft)
            ReaderButton("Rotate Right", symbol: "rotate.right", action: rotateRight)

            separator
            ReaderButton("Single Page", symbol: "doc.text", isSelected: !capabilities.paginated || !showsTwoPages) {
                showsTwoPages = false
            }
            .disabled(!capabilities.paginated)
            .help("Single Page")
            ReaderButton("Two Pages", symbol: "rectangle.split.2x1", isSelected: capabilities.paginated && showsTwoPages) {
                showsTwoPages = true
            }
            .disabled(!capabilities.paginated)
            .help(capabilities.paginated ? "Two Pages" : "Facing pages is available for PDFs")
            ReaderButton("Continuous Scrolling", symbol: "rectangle.split.1x2", isSelected: capabilities.paginated && scrollsContinuously) {
                scrollsContinuously.toggle()
            }
            .disabled(!capabilities.paginated)
            .help(!capabilities.paginated ? "Continuous scrolling is available for PDFs" : scrollsContinuously ? "Turn off continuous scrolling" : "Turn on continuous scrolling")

            separator
            ReaderButton("Open File in Split View", symbol: "text.page.and.line.vertical.and.text.page", action: openSplit)
                .help("Open File in Split View")
                .contextMenu {
                    if let closeSplit { Button("Return to Single View", systemImage: "rectangle", action: closeSplit) }
                }

            SignatureButton(canAnnotate: signatureAction != nil, place: { signatureAction?($0) })

            if let annotationTools {
                separator
                annotationTools
            }

            Spacer(minLength: 12)
            searchControl
                .disabled(!capabilities.sourceText)
                .help(capabilities.sourceText ? "Find in This PDF" : "Text search is unavailable for images")
            separator
            ReaderButton("Zoom Out", symbol: "minus.circle",
                         action: zoomAction(to: zoomLevels.last { $0 < zoomPercent }))
            ReaderButton("Zoom In", symbol: "plus.circle",
                         action: zoomAction(to: zoomLevels.first { $0 > zoomPercent }))
            HStack(spacing: 3) {
                zoomMenu
                HStack(spacing: 3) {
                    ReaderNumberField(label: "Zoom percentage", value: zoomPercent, range: 50...400,
                                      width: 40, acceptsPercentSign: true,
                                      apply: { zoomPercent = $0 })
                    Text("%")
                        .accessibilityHidden(true)
                }
                .background(ZoomScrollControl(value: $zoomPercent))
                .help("Scroll up to zoom in, down to zoom out")
            }
            .fixedSize()
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16)
        .frame(height: 48)
        .modifier(WorkspacePanel())
    }

    private var bookmarkButton: some View {
        let isBookmarked = bookmarkedPages.contains(currentPage)
        return ReaderButton(isBookmarked ? "Remove Page Bookmark" : "Bookmark Page",
                            symbol: isBookmarked ? "bookmark.fill" : "bookmark",
                            isSelected: isBookmarked,
                            action: capabilities.paginated ? {
                                if isBookmarked {
                                    bookmarkedPages.remove(currentPage)
                                } else {
                                    bookmarkedPages.insert(currentPage)
                                }
                            } : nil)
            .help("\(isBookmarked ? "Remove bookmark" : "Bookmark this page"). Right-click to view bookmarked pages.")
            .contextMenu {
                Text("Bookmarked Pages")
                let pages = bookmarkedPages.filter { (1...pageCount).contains($0) }.sorted()
                if pages.isEmpty {
                    Text("No bookmarked pages")
                } else {
                    ForEach(pages, id: \.self) { page in
                        Button("Page \(page)") { jumpToPage(page) }
                    }
                }
            }
    }

    private var searchControl: some View {
        HStack(spacing: 0) {
            ReaderButton(CommandShortcut.find.title, symbol: "magnifyingglass") {
                if showsSearch {
                    isSearchFocused = true
                } else {
                    showsSearch = true
                }
            }
            .keyboardShortcut(CommandShortcut.find.binding)
            .help("Find in This PDF")

            if showsSearch && capabilities.sourceText {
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
                if acceptsPercentSign || !isFocused || draft == String(oldValue) { draft = String(value) }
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
    case history = "History"

    var symbol: String {
        switch self {
        case .thumbnails: "square.grid.2x2"
        case .outline: "list.bullet.indent"
        case .files: "folder"
        case .comments: "bubble.left"
        case .history: "clock.arrow.circlepath"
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
    let supportsOutline: Bool
    @Binding var layout: ReaderSidebarLayout
    let drag: (SidebarPanel) -> PanelDrag
    let isAnnotating: Bool
    let toggleAnnotations: (() -> Void)?
    let leaveAnnotations: () -> Void
    @Namespace private var selectionAnimation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                    .disabled(panel == .outline && !supportsOutline)
                    .help(panel == .outline && !supportsOutline ? "Outline is available for PDFs" : !isAnnotating && layout.isSelected(panel) ? "Hide \(panel.rawValue)" : "Show \(panel.rawValue)")
            }
            Divider().frame(width: 24)
            ReaderButton("Annotate", symbol: "pencil.and.outline", isSelected: false,
                         selectionColor: Color(nsColor: .systemTeal), action: toggleAnnotations)
                .background { selectionHighlight(selected: isAnnotating) }
                .accessibilityAddTraits(isAnnotating ? .isSelected : [])
                .help(isAnnotating ? "Hide Annotation Tools" : "Annotate")
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .frame(width: ReaderSidebarLayout.railWidth)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar views")
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: layout)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: isAnnotating)
    }

    @ViewBuilder
    private func selectionHighlight(selected: Bool, slides: Bool = true) -> some View {
        if selected {
            if slides && !reduceMotion {
                Color.clear
                    .modifier(WorkspaceRailSelection(selected: true))
                    .matchedGeometryEffect(id: "sidebarSelection", in: selectionAnimation)
                    .allowsHitTesting(false)
            } else {
                Color.clear
                    .modifier(WorkspaceRailSelection(selected: true))
                    .allowsHitTesting(false)
            }
        }
    }

    private func place(_ panel: SidebarPanel, onTop: Bool) {
        guard panel != .outline || supportsOutline else { return }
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
        .background { selectionHighlight(selected: isSelected, slides: panel == layout.top) }
        .accessibilityLabel(panel.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ThumbnailSidebar: View {
    let pageCount: Int
    let currentPage: Int
    let tab: OpenedDocument
    let navigate: (Int) -> Void
    private let selectionColor = Color(red: 153 / 255, green: 175 / 255, blue: 243 / 255)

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
                            .id("\(tab.annotationRevision)-\(tab.layoutRevision)")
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

