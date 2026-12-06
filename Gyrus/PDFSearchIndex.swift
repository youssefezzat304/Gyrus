import Foundation
import PDFKit
import Vision

struct PDFSearchMatch: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let pageIndex: Int
        let location: Int
    }

    struct Snippet: Equatable, Sendable {
        let leading: String
        let match: String
        let trailing: String
    }

    let pageIndex: Int
    let location: Int
    let snippet: Snippet
    let bounds: [CGRect]

    var id: ID { ID(pageIndex: pageIndex, location: location) }
}

actor PDFSearchIndex {
    struct Batch: Sendable {
        let matches: [PDFSearchMatch]
        let indexedPages: Int
        let unreadablePages: Int
    }

    private let data: Data
    private var password: String?
    private var document: PDFDocument?
    private var pages: [PageText] = []
    private var unreadablePages = 0

    init(data: Data, password: String? = nil) {
        self.data = data
        self.password = password
    }

    func cachedMatches(for query: String) throws -> Batch {
        var matches: [PDFSearchMatch] = []
        for (index, page) in pages.enumerated() {
            try Task.checkCancellation()
            matches += find(query, in: page, at: index)
        }
        return Batch(matches: matches, indexedPages: pages.count, unreadablePages: unreadablePages)
    }

    func indexNextPage(for query: String) throws -> Batch? {
        try Task.checkCancellation()
        if document == nil {
            guard let opened = PDFDocument(data: data) else { throw SearchError.unreadableDocument }
            if opened.isLocked, let password { _ = opened.unlock(withPassword: password) }
            self.password = nil
            guard !opened.isLocked else { throw SearchError.unreadableDocument }
            document = opened
        }

        guard let document, pages.count < document.pageCount else { return nil }
        let index = pages.count
        let contents: PageText
        do {
            guard let page = document.page(at: index) else { throw SearchError.unreadablePage }
            if let text = page.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                contents = .embedded(text)
            } else {
                contents = try recognize(page)
            }
        } catch {
            unreadablePages += 1
            contents = .empty
        }
        pages.append(contents)
        try Task.checkCancellation()
        return Batch(matches: find(query, in: contents, at: index),
                     indexedPages: pages.count, unreadablePages: unreadablePages)
    }

    private func find(_ query: String, in page: PageText, at index: Int) -> [PDFSearchMatch] {
        let text: String
        switch page {
        case .embedded(let value), .recognized(let value, _, _, _):
            text = value
        case .empty:
            return []
        }

        let pattern = query.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: "\\s+")
        guard !pattern.isEmpty,
              let matcher = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }

        let source = text as NSString
        return matcher.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            PDFSearchMatch(pageIndex: index, location: match.range.location,
                           snippet: snippet(in: source, around: match.range),
                           bounds: bounds(for: match.range, in: page, at: index))
        }
    }

    private func bounds(for range: NSRange, in contents: PageText, at index: Int) -> [CGRect] {
        switch contents {
        case .embedded:
            guard let page = document?.page(at: index),
                  let selection = page.selection(for: range) else { return [] }
            return selection.selectionsByLine().map { $0.bounds(for: page) }.filter { !$0.isEmpty }
        case .recognized(_, let lines, let imageSize, let imageToPage):
            return lines.compactMap { line in
                let intersection = NSIntersectionRange(line.range, range)
                guard intersection.length > 0 else { return nil }
                let local = NSRange(location: intersection.location - line.range.location,
                                    length: intersection.length)
                let matchBounds = Range(local, in: line.candidate.string)
                    .flatMap { try? line.candidate.boundingBox(for: $0)?.boundingBox }
                let rect = matchBounds ?? line.bounds
                return CGRect(x: rect.minX * imageSize.width, y: rect.minY * imageSize.height,
                              width: rect.width * imageSize.width, height: rect.height * imageSize.height)
                    .applying(imageToPage)
            }
        case .empty:
            return []
        }
    }

    private func snippet(in text: NSString, around range: NSRange) -> PDFSearchMatch.Snippet {
        let range = text.rangeOfComposedCharacterSequences(for: range)
        let start = max(0, range.location - 28)
        let end = min(text.length, NSMaxRange(range) + 52)
        let context = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let before = text.substring(with: NSRange(location: context.location, length: range.location - context.location))
        let after = text.substring(with: NSRange(location: NSMaxRange(range), length: NSMaxRange(context) - NSMaxRange(range)))

        var leading = collapseWhitespace(before)
        if !leading.isEmpty && before.last?.isWhitespace == true { leading += " " }
        if context.location > 0 { leading = "…" + leading }

        var trailing = collapseWhitespace(after)
        if !trailing.isEmpty && after.first?.isWhitespace == true { trailing = " " + trailing }
        if NSMaxRange(context) < text.length { trailing += "…" }

        return PDFSearchMatch.Snippet(leading: leading,
                                      match: collapseWhitespace(text.substring(with: range)),
                                      trailing: trailing)
    }

    private func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func recognize(_ page: PDFPage) throws -> PageText {
        guard let source = page.pageRef else { throw SearchError.unreadablePage }
        let crop = source.getBoxRect(.cropBox)
        let rotated = !source.rotationAngle.isMultiple(of: 180)
        let width = rotated ? crop.height : crop.width
        let height = rotated ? crop.width : crop.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw SearchError.unreadablePage }

        let scale = min(3, 2400 / max(width, height))
        let pixelsWide = max(1, Int((width * scale).rounded(.up)))
        let pixelsHigh = max(1, Int((height * scale).rounded(.up)))
        let imageBounds = CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh)
        guard let context = CGContext(data: nil, width: pixelsWide, height: pixelsHigh,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw SearchError.unreadablePage
        }

        context.setFillColor(gray: 1, alpha: 1)
        context.fill(imageBounds)
        let pageToImage = source.getDrawingTransform(.cropBox, rect: imageBounds, rotate: 0,
                                                     preserveAspectRatio: true)
        context.concatenate(pageToImage)
        context.drawPDFPage(source)
        guard let image = context.makeImage() else { throw SearchError.unreadablePage }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image).perform([request])

        var text = ""
        var offset = 0
        var lines: [OCRLine] = []
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let length = candidate.string.utf16.count
            lines.append(OCRLine(range: NSRange(location: offset, length: length),
                                 candidate: candidate, bounds: observation.boundingBox))
            text += candidate.string + "\n"
            offset += length + 1
        }
        return .recognized(text, lines, imageBounds.size, pageToImage.inverted())
    }

    private enum PageText {
        case embedded(String)
        case recognized(String, [OCRLine], CGSize, CGAffineTransform)
        case empty
    }

    private struct OCRLine {
        let range: NSRange
        let candidate: VNRecognizedText
        let bounds: CGRect
    }

    private enum SearchError: Error {
        case unreadableDocument
        case unreadablePage
    }
}
