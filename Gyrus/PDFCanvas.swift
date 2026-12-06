import PDFKit
import SwiftUI

struct OpenedPDF: Identifiable {
    let id = UUID()
    let recentFile: RecentPDF
    let document: PDFDocument

    var filename: String { recentFile.filename }
}

struct PDFCanvas: NSViewRepresentable {
    let document: PDFDocument
    let zoomPercent: Int
    @Binding var currentPage: Int

    func makeNSView(context: Context) -> DocumentView {
        let view = DocumentView()
        view.backgroundColor = .underPageBackgroundColor
        view.displayMode = .singlePageContinuous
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
        view.updateScale()
    }

    final class DocumentView: PDFView {
        var zoomPercent = 100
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
            updateScale()
        }

        func updateScale() {
            guard let pageWidth = document?.page(at: 0)?.bounds(for: .cropBox).width,
                  pageWidth > 0, bounds.width > 64 else { return }

            let fitWidth = min(680, bounds.width - 64)
            let targetScale = fitWidth / pageWidth * CGFloat(zoomPercent) / 100
            let scale = min(maxScaleFactor, max(minScaleFactor, targetScale))
            if abs(scaleFactor - scale) > 0.001 {
                scaleFactor = scale
            }
        }

        @objc private func pageDidChange() {
            guard let document, let currentPage else { return }
            let index = document.index(for: currentPage)
            guard (0..<document.pageCount).contains(index) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.document === document else { return }
                self.onPageChange?(index + 1)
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
