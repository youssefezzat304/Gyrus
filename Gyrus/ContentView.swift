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
    @AppStorage("recentPDFs") private var recentPDFData = Data()

    private var selectedTabID: UUID? {
        tabs.indices.contains(selectedTabIndex) ? tabs[selectedTabIndex].id : nil
    }

    private var recentFiles: [RecentPDF] {
        (try? JSONDecoder().decode([RecentPDF].self, from: recentPDFData)) ?? []
    }

    var body: some View {
        Group {
            if tabs.isEmpty {
                HomeView(recentFiles: recentFiles, openFile: { showsFilePicker = true }, openRecent: reopenPDF)
            } else {
                VStack(spacing: 0) {
                    documentBar
                    Divider()
                    documentReaders
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .frame(minWidth: 960, minHeight: 600)
        .toolbar {
            if tabs.isEmpty {
                ToolbarItem(placement: .principal) {
                    Text("Gyrus")
                        .font(.system(size: 13, weight: .semibold))
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ReaderWindowToolbar(openPDF: { showsFilePicker = true })
            }
        }
        .fileImporter(isPresented: $showsFilePicker, allowedContentTypes: [.pdf], onCompletion: openPDF)
        .sheet(item: $lockedPDF) { pdf in
            PDFPasswordSheet(filename: pdf.filename) { password in
                guard pdf.document.unlock(withPassword: password) else { return false }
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
    }

    private var documentReaders: some View {
        ZStack {
            ForEach(tabs) { tab in
                let isSelected = tab.id == selectedTabID
                DocumentReader(tab: tab)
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
                        documentTab(tab)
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

    private func documentTab(_ tab: OpenedPDF) -> some View {
        let isSelected = tab.id == selectedTabID

        return HStack(spacing: 8) {
            if isSelected {
                ReaderButton("Close Document", symbol: "xmark", action: closeSelectedTab)
            }

            Button {
                if let index = tabs.firstIndex(where: { $0.id == tab.id }) {
                    selectedTabIndex = index
                }
            } label: {
                Text(tab.filename)
                    .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: tabs.count > 1 ? 236 : 620, alignment: .leading)
                    .padding(.horizontal, isSelected ? 0 : 10)
                    .frame(height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .help(tab.filename)

            if isSelected {
                ReaderButton("Rename Document", symbol: "pencil")
            }
        }
        .background(
            isSelected && tabs.count > 1 ? Color.accentColor.opacity(0.16) : .clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
    }

    private func reopenPDF(_ recent: RecentPDF) {
        do {
            openPDF(.success(try recent.resolveURL()))
        } catch {
            openError = "“\(recent.filename)” is no longer available. Find it again with Open File."
        }
    }

    private func openPDF(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard let document = PDFDocument(data: data) else {
                openError = "“\(url.lastPathComponent)” could not be read as a PDF."
                return
            }

            let pdf = OpenedPDF(recentFile: RecentPDF(url: url), document: document)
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
        let nextIndex = min(selectedTabIndex + 1, tabs.count)
        tabs.insert(pdf, at: nextIndex)
        selectedTabIndex = nextIndex

        let newRecentFiles = [pdf.recentFile] + recentFiles.filter { $0.id != pdf.recentFile.id }
        if let data = try? JSONEncoder().encode(Array(newRecentFiles.prefix(30))) {
            recentPDFData = data
        }
    }

    private func closeSelectedTab() {
        guard tabs.indices.contains(selectedTabIndex) else { return }
        tabs.remove(at: selectedTabIndex)
        selectedTabIndex = max(0, min(selectedTabIndex, tabs.count - 1))
    }
}

private struct DocumentReader: View {
    let tab: OpenedPDF
    @State private var zoomPercent = 100
    @State private var currentPage = 1

    private var pageCount: Int { tab.document.pageCount }

    var body: some View {
        VStack(spacing: 0) {
            ReaderToolbar(pageCount: pageCount, currentPage: currentPage, zoomPercent: $zoomPercent)
            Divider()
            HStack(spacing: 0) {
                ThumbnailSidebar(pageCount: pageCount, currentPage: currentPage, document: tab.document)
                    .frame(width: 192)
                Divider()
                PDFCanvas(document: tab.document, zoomPercent: zoomPercent, currentPage: $currentPage)
                Divider()
                Color(nsColor: .controlBackgroundColor)
                    .frame(width: 232)
                    .accessibilityHidden(true)
            }
        }
    }

}

private struct ReaderWindowToolbar: ToolbarContent {
    let openPDF: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 4) {
                ReaderButton("Toggle Sidebar", symbol: "sidebar.left")
                ReaderButton("Back", symbol: "chevron.left")
                ReaderButton("Forward", symbol: "chevron.right")
            }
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
    private let zoomLevels = [50, 75, 100, 125, 150, 200, 300, 400]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            toolbar(showsTitles: true)
            toolbar(showsTitles: false)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    private func toolbar(showsTitles: Bool) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("Page")
                value("\(currentPage)")
                Text("of \(pageCount)")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Page \(currentPage) of \(pageCount)")

            separator
            ReaderButton("Rotate Left", symbol: "rotate.left")
            ReaderButton("Rotate Right", symbol: "rotate.right")
            ReaderButton("Delete Page", symbol: "trash")
            ReaderButton("Move Page", symbol: "arrow.up.and.down.and.arrow.left.and.right", hasMenu: true)
            ReaderButton("Insert Page", symbol: "doc.badge.plus")
            separator
            ReaderButton("Draw", symbol: "pencil.tip", showsTitle: showsTitles)
            ReaderButton("Highlight", symbol: "highlighter", showsTitle: showsTitles)
            ReaderButton("Add Text", symbol: "text.badge.plus", showsTitle: showsTitles)
            ReaderButton("Edit Text", symbol: "character.cursor.ibeam", showsTitle: showsTitles)
            ReaderButton("Sign", symbol: "signature", showsTitle: showsTitles, hasMenu: true)

            Spacer(minLength: 12)

            ReaderButton("Search", symbol: "magnifyingglass")
            separator
            ReaderButton("Zoom Out", symbol: "minus.circle",
                         action: zoomAction(to: zoomLevels.last { $0 < zoomPercent }))
            ReaderButton("Zoom In", symbol: "plus.circle",
                         action: zoomAction(to: zoomLevels.first { $0 > zoomPercent }))
            zoomMenu
        }
        .font(.system(size: 13))
    }

    private var separator: some View {
        Divider()
            .frame(height: 20)
            .padding(.horizontal, 4)
    }

    private var zoomMenu: some View {
        Menu {
            Picker("Zoom", selection: $zoomPercent) {
                ForEach(zoomLevels, id: \.self) { level in
                    Text("\(level)%").tag(level)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text("\(zoomPercent)%")
                    .monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Zoom")
        .accessibilityValue("\(zoomPercent)%")
    }

    private func zoomAction(to level: Int?) -> (() -> Void)? {
        guard let level else { return nil }
        return { zoomPercent = level }
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .monospacedDigit()
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.quaternary)
            }
    }
}

private struct ReaderButton: View {
    let title: String
    let symbol: String
    var showsTitle: Bool
    var hasMenu: Bool
    var action: (() -> Void)?

    init(_ title: String, symbol: String, showsTitle: Bool = false, hasMenu: Bool = false,
         action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.showsTitle = showsTitle
        self.hasMenu = hasMenu
        self.action = action
    }

    var body: some View {
        Button {
            action?()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                if showsTitle {
                    Text(title)
                        .font(.system(size: 13))
                }
                if hasMenu {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
            }
            .padding(.horizontal, 5)
            .frame(minWidth: 28, minHeight: 28)
            .fixedSize()
        }
        .buttonStyle(ReaderPlaceholderButtonStyle())
        .foregroundStyle(action == nil ? .secondary : .primary)
        .accessibilityLabel(title)
        .disabled(action == nil)
    }
}

private struct ReaderPlaceholderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

private struct ThumbnailSidebar: View {
    let pageCount: Int
    let currentPage: Int
    let document: PDFDocument
    private let selectionColor = Color(nsColor: .systemTeal)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                segment("Thumbnails", symbol: "square.grid.2x2", isSelected: true)
                segment("Outline", symbol: "list.bullet.indent", isSelected: false)
            }
            .padding(3)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            .padding(.vertical, 10)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sidebar view")

            Divider()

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
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Document sidebar")
    }

    private func segment(_ title: String, symbol: String, isSelected: Bool) -> some View {
        Button(action: {}) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .frame(width: 34, height: 26)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(selectionColor.opacity(0.16))
                    }
                }
        }
        .buttonStyle(ReaderPlaceholderButtonStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(true)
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

private struct SidebarScrollbarStyle: NSViewRepresentable {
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
