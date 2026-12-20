import AppKit
import PDFKit

enum PDFTextMarkup: String, CaseIterable, Codable {
    case highlight = "Highlight"
    case underline = "Underline"
    case strikethrough = "Strikethrough"

    var symbol: String {
        switch self {
        case .highlight: "highlighter"
        case .underline: "underline"
        case .strikethrough: "strikethrough"
        }
    }

    var subtype: PDFAnnotationSubtype {
        switch self {
        case .highlight: .highlight
        case .underline: .underline
        case .strikethrough: .strikeOut
        }
    }

    var identifier: String { String(subtype.rawValue.dropFirst()) }

    var defaultStyle: PDFMarkupStyle {
        switch self {
        case .highlight: PDFMarkupStyle(color: .yellow)
        case .underline: PDFMarkupStyle(color: .blue)
        case .strikethrough: PDFMarkupStyle(color: .red)
        }
    }
}

enum PDFMarkupColor: String, CaseIterable, Codable {
    case gray, red, pink, orange, yellow, green, teal, blue, purple

    var baseColor: NSColor {
        let rgb: (CGFloat, CGFloat, CGFloat) = switch self {
        case .gray: (0.33, 0.35, 0.39)
        case .red: (0.92, 0.25, 0.28)
        case .pink: (0.93, 0.25, 0.52)
        case .orange: (1.00, 0.51, 0.15)
        case .yellow: (0.98, 0.74, 0.07)
        case .green: (0.10, 0.71, 0.43)
        case .teal: (0.04, 0.66, 0.79)
        case .blue: (0.16, 0.43, 0.93)
        case .purple: (0.54, 0.32, 0.91)
        }
        return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
    }

    func highlightColor(dark: Bool) -> NSColor {
        let color = dark ? baseColor.blended(withFraction: 0.18, of: .black) ?? baseColor : baseColor
        return color.withAlphaComponent(dark ? 0.52 : 0.55)
    }

    func swatchColor(dark: Bool) -> NSColor {
        dark ? baseColor.blended(withFraction: 0.47, of: .black) ?? baseColor : baseColor
    }
}

enum PDFMarkupStroke: String, CaseIterable, Codable {
    case thin = "Thin"
    case medium = "Medium"
    case thick = "Thick"

    var width: CGFloat {
        switch self {
        case .thin: 1
        case .medium: 2
        case .thick: 4
        }
    }
}

struct PDFMarkupStyle: Equatable, Codable {
    var color: PDFMarkupColor
    var stroke: PDFMarkupStroke = .thin
}

struct PDFMarkup {
    let kind: PDFTextMarkup
    let style: PDFMarkupStyle?
    let regions: [CGRect]

    private static let namePrefix = "gyrus-markup-v1"

    init?(_ annotation: PDFAnnotation) {
        let stored = Self.storedStyle(of: annotation)
        if annotation.type == "Ink", let stored, stored.kind != .highlight {
            kind = stored.kind
            style = stored.style
            let bounds = annotation.bounds
            regions = (annotation.paths ?? []).map {
                $0.bounds.offsetBy(dx: bounds.minX, dy: bounds.minY).insetBy(dx: 0, dy: -0.5)
            }
        } else if let kind = PDFTextMarkup.allCases.first(where: { $0.identifier == annotation.type }) {
            self.kind = kind
            style = stored?.kind == kind ? stored?.style : nil
            regions = Self.quadRegions(of: annotation)
        } else {
            return nil
        }
    }

    static func makeAnnotation(_ kind: PDFTextMarkup, style: PDFMarkupStyle, lines: [CGRect],
                               dark: Bool) -> PDFAnnotation? {
        guard let first = lines.first else { return nil }
        let bounds = lines.dropFirst().reduce(first) { $0.union($1) }
        let usesInk = kind != .highlight && style.stroke != .thin
        let annotation: PDFAnnotation
        if usesInk {
            // PDFKit draws native text markup at a fixed width. Ink honors the chosen stroke.
            let padding = style.stroke.width / 2
            let inkBounds = bounds.insetBy(dx: -padding, dy: -padding)
            annotation = PDFAnnotation(bounds: inkBounds, forType: .ink, withProperties: nil)
            let border = PDFBorder()
            border.lineWidth = style.stroke.width
            annotation.border = border
            for line in lines {
                let center = kind == .underline ? line.minY + 1 : line.midY
                let y = center - inkBounds.minY
                let path = NSBezierPath()
                path.move(to: NSPoint(x: line.minX - inkBounds.minX, y: y))
                path.line(to: NSPoint(x: line.maxX - inkBounds.minX, y: y))
                annotation.add(path)
            }
        } else {
            annotation = textAnnotation(kind.subtype, bounds: bounds, lines: lines)
        }
        annotation.color = kind == .highlight ? style.color.highlightColor(dark: dark) : style.color.baseColor
        let name = [namePrefix, kind.identifier, style.color.rawValue, style.stroke.rawValue, UUID().uuidString]
        annotation.setValue(name.joined(separator: "/"), forAnnotationKey: .name)
        return annotation
    }

    static func highlightColor(for annotation: PDFAnnotation, dark: Bool) -> NSColor? {
        guard annotation.type == PDFTextMarkup.highlight.identifier,
              let stored = storedStyle(of: annotation), stored.kind == .highlight else { return nil }
        return stored.style.color.highlightColor(dark: dark)
    }

    static func hasComment(_ annotation: PDFAnnotation) -> Bool {
        [commentText(in: annotation), annotation.contents, annotation.popup?.contents].contains {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    private static let commentKey = PDFAnnotationKey(rawValue: "/GyrusComment")

    static func commentText(in annotation: PDFAnnotation) -> String? {
        annotation.value(forAnnotationKey: commentKey) as? String
    }

    static func storeCommentText(_ text: String, on annotation: PDFAnnotation) -> Bool {
        annotation.setValue(text, forAnnotationKey: commentKey)
    }

    enum CommentField {
        case metadata, contents

        func value(in annotation: PDFAnnotation) -> String? {
            switch self {
            case .metadata: PDFMarkup.commentText(in: annotation)
            case .contents: annotation.contents
            }
        }

        func set(_ text: String?, on annotation: PDFAnnotation) -> Bool {
            switch self {
            case .metadata:
                if let text { return PDFMarkup.storeCommentText(text, on: annotation) }
                if value(in: annotation) == nil { return true }
                annotation.removeValue(forAnnotationKey: PDFMarkup.commentKey)
                return value(in: annotation) == nil
            case .contents:
                annotation.contents = text
                return annotation.contents == text
            }
        }
    }

    static func makeComment(_ markdown: String, lines: [CGRect], id: String) -> PDFAnnotation? {
        guard let first = lines.first else { return nil }
        let bounds = lines.dropFirst().reduce(first) { $0.union($1) }
        let annotation = textAnnotation(.highlight, bounds: bounds, lines: lines)
        annotation.color = NSColor(srgbRed: 0.53, green: 0.64, blue: 0.78, alpha: 0.36)
        // A separate PDF dictionary entry keeps PDFKit from drawing its native note badge.
        guard storeCommentText(markdown, on: annotation) else { return nil }
        annotation.setValue("gyrus-comment/" + id, forAnnotationKey: .name)
        return annotation
    }

    private static func textAnnotation(_ type: PDFAnnotationSubtype, bounds: CGRect, lines: [CGRect]) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: bounds, forType: type, withProperties: nil)
        annotation.quadrilateralPoints = lines.flatMap { line in
            let rect = line.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            return [
                NSPoint(x: rect.minX, y: rect.maxY), NSPoint(x: rect.maxX, y: rect.maxY),
                NSPoint(x: rect.minX, y: rect.minY), NSPoint(x: rect.maxX, y: rect.minY)
            ].map(NSValue.init(point:))
        }
        return annotation
    }

    func overlaps(_ lines: [CGRect]) -> Bool {
        regions.contains { region in
            lines.contains { !region.intersection($0).isEmpty }
        }
    }

    func matches(_ lines: [CGRect]) -> Bool {
        guard regions.count == lines.count else { return false }
        return zip(regions, lines).allSatisfy { region, line in
            abs(region.minX - line.minX) < 0.25 && abs(region.maxX - line.maxX) < 0.25 &&
                line.insetBy(dx: 0, dy: -0.25).contains(CGPoint(x: line.midX, y: region.midY))
        }
    }

    private static func storedStyle(of annotation: PDFAnnotation) -> (kind: PDFTextMarkup, style: PDFMarkupStyle)? {
        guard let name = annotation.value(forAnnotationKey: .name) as? String else { return nil }
        let fields = name.split(separator: "/")
        guard fields.count == 5, fields[0] == namePrefix,
              let kind = PDFTextMarkup.allCases.first(where: { $0.identifier == fields[1] }),
              let color = PDFMarkupColor(rawValue: String(fields[2])),
              let stroke = PDFMarkupStroke(rawValue: String(fields[3])) else { return nil }
        return (kind, PDFMarkupStyle(color: color, stroke: stroke))
    }

    static func quadRegions(of annotation: PDFAnnotation) -> [CGRect] {
        let points = (annotation.quadrilateralPoints ?? []).map(\.pointValue)
        guard !points.isEmpty, points.count.isMultiple(of: 4) else { return [annotation.bounds] }
        return stride(from: 0, to: points.count, by: 4).map { offset in
            let quad = points[offset..<offset + 4]
            let x = quad.map(\.x)
            let y = quad.map(\.y)
            let minX = x.min() ?? 0
            let minY = y.min() ?? 0
            return CGRect(x: minX + annotation.bounds.minX, y: minY + annotation.bounds.minY,
                          width: (x.max() ?? 0) - minX, height: (y.max() ?? 0) - minY)
        }
    }
}
