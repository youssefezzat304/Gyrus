import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum ConversionFormat: String {
    case docx = "DOCX"
    case rtf = "RTF"
    case text = "TXT"
    case png = "PNG"
    case jpeg = "JPEG"
    case pdf = "PDF"
    case tiff = "TIFF"

    static let inputs: [Self] = [.docx, .rtf, .text, .png, .jpeg, .pdf]

    var outputs: [Self] {
        switch self {
        case .docx, .rtf, .text, .png, .jpeg: [.pdf]
        case .pdf: [.text, .tiff]
        case .tiff: []
        }
    }

    var contentType: UTType {
        switch self {
        case .docx: UTType(importedAs: "org.openxmlformats.wordprocessingml.document")
        case .rtf: .rtf
        case .text: .plainText
        case .png: .png
        case .jpeg: .jpeg
        case .pdf: .pdf
        case .tiff: .tiff
        }
    }
}

enum DocumentConversion {
    @MainActor
    static func convert(_ url: URL, from source: ConversionFormat, to destination: ConversionFormat) throws -> Data {
        guard source.outputs.contains(destination) else { throw ConversionError.unsupported }
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

        switch source {
        case .docx: return try textPDF(url, type: .officeOpenXML)
        case .rtf: return try textPDF(url, type: .rtf)
        case .text: return try textPDF(url, type: .plain)
        case .png, .jpeg:
            guard let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else {
                throw ConversionError.unreadable
            }
            let document = PDFDocument()
            document.insert(page, at: 0)
            guard let data = document.dataRepresentation() else { throw ConversionError.output }
            return data
        case .pdf:
            guard let document = PDFDocument(url: url), document.pageCount > 0 else {
                throw ConversionError.unreadable
            }
            guard !document.isLocked else { throw ConversionError.locked }
            if destination == .text {
                guard let text = document.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ConversionError.noText
                }
                return Data(text.utf8)
            }
            return try tiff(from: document)
        case .tiff: throw ConversionError.unsupported
        }
    }

    @MainActor
    private static func textPDF(_ url: URL, type: NSAttributedString.DocumentType) throws -> Data {
        let contents = try NSAttributedString(url: url, options: [.documentType: type], documentAttributes: nil)
        let paper = CGSize(width: 612, height: 792)
        let margin: CGFloat = 54
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: paper.width - 2 * margin, height: 100))
        guard let storage = textView.textStorage, let layout = textView.layoutManager,
              let container = textView.textContainer else { throw ConversionError.output }

        textView.textContainerInset = .zero
        textView.appearance = NSAppearance(named: .aqua)
        storage.setAttributedString(contents)
        layout.ensureLayout(for: container)
        textView.setFrameSize(CGSize(width: textView.bounds.width,
                                     height: max(1, ceil(layout.usedRect(for: container).maxY))))

        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("pdf")
        defer { try? FileManager.default.removeItem(at: destination) }

        let settings = NSPrintInfo(dictionary: [.jobSavingURL: destination])
        settings.jobDisposition = .save
        settings.paperSize = paper
        settings.topMargin = margin
        settings.bottomMargin = margin
        settings.leftMargin = margin
        settings.rightMargin = margin
        settings.horizontalPagination = .clip
        settings.verticalPagination = .automatic
        settings.isHorizontallyCentered = false
        settings.isVerticallyCentered = false

        let operation = NSPrintOperation(view: textView, printInfo: settings)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.run() else { throw ConversionError.output }
        return try Data(contentsOf: destination)
    }

    private static func tiff(from document: PDFDocument) throws -> Data {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString,
                                                          document.pageCount, nil) else {
            throw ConversionError.output
        }

        for index in 0..<document.pageCount {
            try autoreleasepool {
                guard let page = document.page(at: index) else { throw ConversionError.unreadable }
                let thumbnail = page.thumbnail(of: CGSize(width: 2000, height: 2000), for: .cropBox)
                guard let image = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    throw ConversionError.output
                }
                CGImageDestinationAddImage(output, image, nil)
            }
        }

        guard CGImageDestinationFinalize(output) else { throw ConversionError.output }
        return data as Data
    }

    private enum ConversionError: LocalizedError {
        case unsupported, unreadable, output, locked, noText

        var errorDescription: String? {
            switch self {
            case .unsupported: "These formats can’t be converted to one another."
            case .unreadable: "The selected file could not be read."
            case .output: "The converted file could not be created."
            case .locked: "Unlock this PDF before converting it."
            case .noText: "This PDF has no selectable text to export."
            }
        }
    }
}
