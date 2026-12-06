import PDFKit
import SwiftUI

@Observable
final class OpenedPDF: Identifiable {
    let id = UUID()
    let document: PDFDocument
    private(set) var recentFile: RecentPDF
    private(set) var editRevision = 0
    private var savedData: Data
    private var savedVersion: FileVersion?
    private var savedEditID: UUID?
    private var undoStack: [Rotation] = []
    private var redoStack: [Rotation] = []

    var filename: String { recentFile.filename }
    var canEdit: Bool { document.allowsDocumentChanges && !document.isEncrypted }
    var hasChanges: Bool { undoStack.last?.id != savedEditID }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    init(recentFile: RecentPDF, document: PDFDocument, data: Data, url: URL) {
        self.recentFile = recentFile
        self.document = document
        savedData = data
        savedVersion = FileVersion(url: url)
    }

    func rotate(page index: Int, by degrees: Int) {
        guard canEdit, let page = document.page(at: index) else { return }
        let next = (page.rotation + degrees + 360) % 360
        let edit = Rotation(page: page, before: page.rotation, after: next)
        undoStack.append(edit)
        redoStack.removeAll()
        applyRotation(next, to: page)
    }

    func undo() {
        guard let edit = undoStack.popLast() else { return }
        redoStack.append(edit)
        applyRotation(edit.before, to: edit.page)
    }

    func redo() {
        guard let edit = redoStack.popLast() else { return }
        undoStack.append(edit)
        applyRotation(edit.after, to: edit.page)
    }

    func save() throws {
        guard hasChanges else { return }
        try write(to: recentFile.resolveURL(), checkOriginal: true)
    }

    func write(to url: URL, checkOriginal: Bool = false) throws {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

        if checkOriginal || url.standardizedFileURL == recentFile.url {
            guard let savedVersion, savedVersion == FileVersion(url: url) else {
                throw SaveError.fileChanged
            }
        }

        let data: Data
        if hasChanges {
            guard let updated = document.dataRepresentation() else { throw SaveError.serializationFailed }
            data = updated
        } else {
            data = savedData
        }

        try data.write(to: url, options: .atomic)
        savedVersion = FileVersion(url: url)
        savedEditID = undoStack.last?.id
        savedData = data
        if url.standardizedFileURL != recentFile.url {
            recentFile = RecentPDF(url: url)
        }
    }

    private func applyRotation(_ degrees: Int, to page: PDFPage) {
        page.rotation = degrees
        editRevision += 1
    }

    private struct Rotation {
        let id = UUID()
        let page: PDFPage
        let before: Int
        let after: Int
    }

    private struct FileVersion: Equatable {
        let fileNumber: NSNumber
        let modified: Date
        let size: NSNumber

        init?(url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileNumber = attributes[.systemFileNumber] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { return nil }
            self.fileNumber = fileNumber
            self.modified = modified
            self.size = size
        }
    }

    private enum SaveError: LocalizedError {
        case fileChanged
        case serializationFailed

        var errorDescription: String? {
            switch self {
            case .fileChanged: "The original file has changed or moved. Use Save As to save your edits to a different file."
            case .serializationFailed: "The edited PDF could not be created."
            }
        }
    }
}

struct PDFPageJump {
    enum Target {
        case page(Int)
        case destination(PDFDestination)
    }

    let id = UUID()
    let target: Target
}

struct PDFCanvas: NSViewRepresentable {
    let document: PDFDocument
    let zoomPercent: Int
    let displayMode: PDFDisplayMode
    let editRevision: Int
    let pageJump: PDFPageJump?
    @Binding var currentPage: Int

    func makeNSView(context: Context) -> DocumentView {
        let view = DocumentView()
        view.backgroundColor = .underPageBackgroundColor
        view.displaysAsBook = false
        view.autoScales = false
        view.minScaleFactor = 0.001
        view.maxScaleFactor = 100
        return view
    }

    func updateNSView(_ view: DocumentView, context: Context) {
        view.zoomPercent = zoomPercent
        if view.document !== document {
            view.document = document
        }
        let currentPage = $currentPage
        view.onPageChange = { currentPage.wrappedValue = $0 }
        let modeChanged = view.displayMode != displayMode
        let documentEdited = view.editRevision != editRevision
        let destination = modeChanged || documentEdited ? view.currentDestination : nil
        if modeChanged {
            view.displayMode = displayMode
        }
        if documentEdited {
            view.editRevision = editRevision
            view.layoutDocumentView()
        }
        view.useOverlayScrollbars()
        view.updateScale()
        if let pageJump, view.handledJump != pageJump.id {
            view.handledJump = pageJump.id
            switch pageJump.target {
            case .page(let number):
                if let page = document.page(at: number - 1) { view.go(to: page) }
            case .destination(let target):
                view.goKeepingZoom(to: target)
            }
        } else if let destination {
            view.goKeepingZoom(to: destination)
        }
    }

    final class DocumentView: PDFView {
        var zoomPercent = 100
        var editRevision = 0
        var handledJump: UUID?
        var onPageChange: ((Int) -> Void)?

        override init(frame: NSRect) {
            super.init(frame: frame)
            NotificationCenter.default.addObserver(
                self, selector: #selector(pageDidChange), name: .PDFViewPageChanged, object: self
            )
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
        }

        override func layout() {
            super.layout()
            useOverlayScrollbars()
            updateScale()
        }

        func useOverlayScrollbars() {
            guard let scrollView = documentView?.enclosingScrollView,
                  scrollView.scrollerStyle != .overlay else { return }
            scrollView.scrollerStyle = .overlay
        }

        func updateScale() {
            guard let document, let firstPage = document.page(at: 0), bounds.width > 64 else { return }

            var pagesWidth = firstPage.bounds(for: .cropBox).width
            var maximumWidth: CGFloat = 680
            let showsSpread = displayMode == .twoUp || displayMode == .twoUpContinuous
            if showsSpread, document.pageCount > 1, let secondPage = document.page(at: 1) {
                pagesWidth += secondPage.bounds(for: .cropBox).width
                maximumWidth *= 2
            }
            guard pagesWidth > 0 else { return }

            let fitWidth = min(maximumWidth, bounds.width - 64)
            let targetScale = fitWidth / pagesWidth * CGFloat(zoomPercent) / 100
            let scale = min(maxScaleFactor, max(minScaleFactor, targetScale))
            if abs(scaleFactor - scale) > 0.001 {
                scaleFactor = scale
            }
        }

        func goKeepingZoom(to destination: PDFDestination) {
            guard let target = destination.copy() as? PDFDestination else { return }
            target.zoom = scaleFactor
            go(to: target)
        }

        @objc private func pageDidChange() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let document = self.document,
                      let page = self.currentPage else { return }
                let index = document.index(for: page)
                if (0..<document.pageCount).contains(index) {
                    self.onPageChange?(index + 1)
                }
            }
        }
    }
}

struct PDFPasswordSheet: View {
    let filename: String
    let unlock: (String) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var showsError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Unlock PDF")
                .font(.headline)
            Text("Enter the password for “\(filename)”.")
            SecureField("Password", text: $password)
            if showsError {
                Text("Incorrect password.")
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Unlock") { showsError = !unlock(password) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 360)
    }
}
