import AppKit
import CoreText
import PDFKit
import SwiftUI

enum PDFDrawingTool: String, CaseIterable {
    case select, hand, pen, highlighter, line, arrow, rectangle, ellipse, diamond, text, note, eraser

    var title: String { self == .ellipse ? "Circle" : self == .note ? "Notes" : rawValue.capitalized }

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .hand: "hand.raised"
        case .pen: "pencil"
        case .highlighter: "highlighter"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .ellipse: "oval"
        case .diamond: "diamond"
        case .text: "textformat"
        case .note: "pad.header"
        case .eraser: "eraser"
        }
    }

    var key: String {
        switch self {
        case .select: "v"
        case .hand: "h"
        case .pen: "p"
        case .highlighter: "m"
        case .line: "l"
        case .arrow: "a"
        case .rectangle: "r"
        case .ellipse: "o"
        case .diamond: "d"
        case .text: "t"
        case .note: "n"
        case .eraser: "e"
        }
    }

    var kind: PDFDrawing.Kind? { PDFDrawing.Kind(rawValue: rawValue) }
}

enum PDFDrawingLayer: String, CaseIterable {
    case back, backward, forward, front

    var title: String {
        switch self {
        case .back: "Send to Back"
        case .backward: "Send Backward"
        case .forward: "Bring Forward"
        case .front: "Bring to Front"
        }
    }

    var symbol: String {
        switch self {
        case .back: "arrow.down.to.line"
        case .backward: "arrow.down"
        case .forward: "arrow.up"
        case .front: "arrow.up.to.line"
        }
    }
}

struct PDFDrawing: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case pen, highlighter, line, arrow, rectangle, ellipse, diamond, text, note, signature

        var hasEndpoints: Bool { self == .line || self == .arrow }
        var isInk: Bool { self == .pen || self == .highlighter }
        var isShape: Bool { self == .rectangle || self == .ellipse || self == .diamond || self == .note }
        var hasFill: Bool { isShape || self == .line || self == .pen }
        var usesStyledAppearance: Bool { self != .highlighter }
        var supportsRoundedEdges: Bool { self == .rectangle || self == .diamond || self == .line || self == .note }

        var subtype: PDFAnnotationSubtype {
            switch self {
            case .pen, .highlighter: .ink
            case .line, .arrow: .line
            case .rectangle, .diamond: .square
            case .ellipse: .circle
            case .text, .note: .freeText
            case .signature: .stamp
            }
        }
    }

    enum TextAlignment: String, CaseIterable, Codable {
        case left, center, right

        var native: NSTextAlignment {
            switch self {
            case .left: .left
            case .center: .center
            case .right: .right
            }
        }
    }

    enum VerticalTextAlignment: String, CaseIterable, Codable {
        case top, middle, bottom

        var symbol: String {
            switch self {
            case .top: "align.vertical.top"
            case .middle: "align.vertical.center"
            case .bottom: "align.vertical.bottom"
            }
        }
    }

    enum ArrowRoute: String, CaseIterable, Codable {
        case straight, curved, elbow
    }

    enum Arrowhead: String, CaseIterable, Codable {
        case none, open, filled

        var native: PDFLineStyle {
            switch self {
            case .none: .none
            case .open: .openArrow
            case .filled: .closedArrow
            }
        }
    }

    enum FontFamily: String, CaseIterable, Codable {
        case handwriting, sans, monospace, serif

        func font(size: CGFloat) -> NSFont {
            switch self {
            case .handwriting: NSFont(name: "Noteworthy-Light", size: size) ?? .systemFont(ofSize: size)
            case .sans: .systemFont(ofSize: size)
            case .monospace: .monospacedSystemFont(ofSize: size, weight: .regular)
            case .serif: NSFont(name: "TimesNewRomanPSMT", size: size) ?? .systemFont(ofSize: size)
            }
        }
    }

    enum StrokePattern: String, CaseIterable, Codable {
        case solid, dashed, dotted

        func dashLengths(width: CGFloat) -> [CGFloat] {
            switch self {
            case .solid: []
            case .dashed: [width * 4, width * 3]
            case .dotted: [0.01, width * 2.5]
            }
        }
    }

    enum Roughness: String, CaseIterable, Codable {
        case clean, sketch, rough

        var amplitude: CGFloat {
            switch self {
            case .clean: 0
            case .sketch: 0.8
            case .rough: 1.8
            }
        }
    }

    struct RGB: Codable, Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat

        init?(_ color: NSColor) {
            guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
            red = rgb.redComponent
            green = rgb.greenComponent
            blue = rgb.blueComponent
        }

        var color: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    }

    struct Style: Codable, Equatable {
        var color: PDFMarkupColor?
        var width: CGFloat = 2
        var opacity: Double = 1
        var fill: PDFMarkupColor?
        var fontSize: CGFloat = 16
        var alignment: TextAlignment = .left

        // Optional additions keep annotations created before the rectangle inspector readable.
        var strokePattern: StrokePattern?
        var roughness: Roughness?
        var roundedEdges: Bool?
        var customStroke: RGB?
        var customFill: RGB?
        var arrowRoute: ArrowRoute?
        var startArrowhead: Arrowhead?
        var endArrowhead: Arrowhead?
        var variablePressure: Bool?
        var fontFamily: FontFamily?
        var verticalAlignment: VerticalTextAlignment?

        var font: NSFont { (fontFamily ?? .sans).font(size: fontSize) }

        var strokeColor: NSColor { (customStroke?.color ?? color?.baseColor ?? .black).withAlphaComponent(opacity) }
        var fillColor: NSColor? { (customFill?.color ?? fill?.baseColor)?.withAlphaComponent(opacity) }

        static func standard(for kind: Kind) -> Self {
            if kind == .note { return Style(fill: .yellow, roundedEdges: true) }
            return kind == .highlighter ? Style(color: .yellow, width: 10, opacity: 0.35) : Style()
        }
    }

    var id = UUID()
    let kind: Kind
    var style: Style
    var points: [CGPoint]
    var text = ""
    var pressureSamples: [CGFloat]?
    var createdAt: Date?
    var link: String?
    var textStyle: Style?
    var signaturePNG: Data?

    var resolvedTextStyle: Style {
        guard kind == .note else { return style }
        // Existing notes inherit their text settings without inheriting the box fill or opacity.
        return textStyle ?? Style(color: style.color, fontSize: style.fontSize, alignment: style.alignment,
                                  customStroke: style.customStroke, fontFamily: style.fontFamily)
    }

    var inspectorStyle: Style {
        guard kind == .note else { return style }
        var result = style
        result.color = resolvedTextStyle.color
        result.customStroke = resolvedTextStyle.customStroke
        return result
    }

    var noteBackgroundColor: NSColor { Self.noteBackgroundColor(for: style) }

    var noteTextBackgroundColor: NSColor? {
        let textStyle = resolvedTextStyle
        guard textStyle.fill != nil || textStyle.customFill != nil else { return nil }
        return Self.noteBackgroundColor(for: textStyle).withAlphaComponent(textStyle.opacity)
    }

    static func noteBackgroundColor(for style: Style) -> NSColor {
        if let custom = style.customFill { return custom.color }
        switch style.fill ?? .yellow {
        case .yellow: return NSColor(srgbRed: 1, green: 0.88, blue: 0.40, alpha: 1)
        case .pink: return NSColor(srgbRed: 0.98, green: 0.75, blue: 0.85, alpha: 1)
        case .green: return NSColor(srgbRed: 0.68, green: 0.93, blue: 0.73, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.64, green: 0.83, blue: 0.98, alpha: 1)
        case .orange: return NSColor(srgbRed: 1, green: 0.84, blue: 0.65, alpha: 1)
        case .gray, .red, .teal, .purple:
            let color = (style.fill ?? .yellow).baseColor
            return color.blended(withFraction: 0.6, of: .white) ?? color
        }
    }

    var noteTextBounds: CGRect {
        let inset = min(12, min(bounds.width, bounds.height) / 8)
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let footer = min(24, rect.height / 3)
        return CGRect(x: rect.minX, y: rect.minY + footer, width: rect.width, height: max(1, rect.height - footer))
    }

    func noteTextLayoutBounds(for text: String) -> CGRect {
        let area = noteTextBounds
        let textStyle = resolvedTextStyle
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = textStyle.alignment.native
        let contents = NSAttributedString(string: text.isEmpty ? " " : text,
                                          attributes: [.font: textStyle.font, .paragraphStyle: paragraph])
        let setter = CTFramesetterCreateWithAttributedString(contents)
        let size = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                        CGSize(width: area.width, height: CGFloat.greatestFiniteMagnitude), nil)
        let height = min(area.height, max(textStyle.fontSize + 6, ceil(size.height) + 2))
        let offset: CGFloat
        switch textStyle.verticalAlignment ?? .top {
        case .top: offset = 0
        case .middle: offset = (area.height - height) / 2
        case .bottom: offset = area.height - height
        }
        return CGRect(x: area.minX, y: area.maxY - height - offset, width: area.width, height: height)
    }

    var noteDateLabel: String {
        guard let createdAt else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM"
        return formatter.string(from: createdAt)
    }

    private static let key = PDFAnnotationKey(rawValue: "/GyrusDrawing")
    private static let namePrefix = "gyrus-drawing-v1/"

    var bounds: CGRect {
        guard let first = points.first else { return .zero }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) {
            $0.union(CGRect(origin: $1, size: .zero))
        }
    }

    var annotationBounds: CGRect {
        if kind == .text { return bounds }
        let arrowSize = kind == .arrow ? max(7, style.width * 4) : 0
        let padding = kind.hasEndpoints || kind.isInk ? max(1, style.width / 2 + arrowSize +
            (style.roughness ?? .clean).amplitude) : 0
        let visualBounds = kind.hasEndpoints ? routedPoints.reduce(bounds) {
            $0.union(CGRect(origin: $1, size: .zero))
        } : bounds
        return visualBounds.insetBy(dx: -padding, dy: -padding)
    }

    static func id(of annotation: PDFAnnotation) -> UUID? {
        if let name = annotation.value(forAnnotationKey: .name) as? String,
           name.hasPrefix(namePrefix) {
            return UUID(uuidString: String(name.dropFirst(namePrefix.count)))
        }
        // PDFKit can omit /NM when serializing FreeText annotations. Our metadata survives.
        guard let metadata = annotation.value(forAnnotationKey: key) as? String,
              let drawing = try? JSONDecoder().decode(Self.self, from: Data(metadata.utf8)) else { return nil }
        return drawing.id
    }

    static func read(_ annotation: PDFAnnotation) -> Self? {
        guard let id = id(of: annotation),
              let metadata = annotation.value(forAnnotationKey: key) as? String,
              var drawing = try? JSONDecoder().decode(Self.self, from: Data(metadata.utf8)),
              drawing.id == id, drawing.points.count >= 2,
              drawing.kind.isInk || drawing.kind == .line || drawing.points.count == 2 else { return nil }

        // Standard PDF fields are also used by other readers that can edit annotations.
        if drawing.kind.isInk || (drawing.kind == .line && drawing.points.count > 2) {
            let origin = drawing.annotationBounds.origin
            drawing = drawing.translated(by: CGSize(width: annotation.bounds.minX - origin.x,
                                                     height: annotation.bounds.minY - origin.y))
        } else if drawing.kind.hasEndpoints {
            drawing.points = [annotation.startPoint, annotation.endPoint].map {
                CGPoint(x: $0.x + annotation.bounds.minX, y: $0.y + annotation.bounds.minY)
            }
        } else if !drawing.kind.isInk {
            drawing.points = [annotation.bounds.origin,
                              CGPoint(x: annotation.bounds.maxX, y: annotation.bounds.maxY)]
        }
        if drawing.kind == .text || drawing.kind == .note { drawing.text = annotation.contents ?? drawing.text }
        return drawing
    }

    func makeAnnotation(comment: String? = nil) -> PDFAnnotation? {
        guard points.count >= 2,
              let data = try? JSONEncoder().encode(self),
              let metadata = String(data: data, encoding: .utf8) else { return nil }
        let annotation: PDFAnnotation
        if kind.usesStyledAppearance {
            annotation = StyledDrawingAnnotation(drawing: self)
        } else {
            annotation = PDFAnnotation(bounds: annotationBounds, forType: kind.subtype, withProperties: nil)
        }
        guard annotation.setValue(metadata, forAnnotationKey: Self.key),
              annotation.setValue(Self.namePrefix + id.uuidString, forAnnotationKey: .name) else { return nil }
        if let comment, !PDFMarkup.storeCommentText(comment, on: annotation) { return nil }
        annotation.color = style.strokeColor
        let border = PDFBorder()
        border.lineWidth = kind == .text || kind == .note ? 0 : style.width
        if let pattern = style.strokePattern, pattern != .solid {
            border.style = .dashed
            border.dashPattern = pattern.dashLengths(width: style.width).map { NSNumber(value: Double($0)) }
        }
        annotation.border = border
        let local = points.map { CGPoint(x: $0.x - annotationBounds.minX, y: $0.y - annotationBounds.minY) }
        switch kind {
        case .signature:
            annotation.contents = "Signature"
        case .pen, .highlighter:
            let path = NSBezierPath()
            path.move(to: local[0])
            for point in local.dropFirst() { path.line(to: point) }
            annotation.add(path)
        case .line, .arrow:
            annotation.startPoint = local[0]
            annotation.endPoint = local[local.count - 1]
            if kind == .arrow {
                annotation.startLineStyle = (style.startArrowhead ?? .none).native
                annotation.endLineStyle = (style.endArrowhead ?? .filled).native
            }
        case .rectangle, .ellipse, .diamond:
            annotation.interiorColor = style.fillColor
        case .text, .note:
            // PDFKit serializes color alpha as annotation opacity, including its appearance stream.
            // A clear border color would make saved notes and text invisible in other PDF viewers.
            annotation.color = .black
            annotation.fontColor = resolvedTextStyle.strokeColor
            annotation.font = resolvedTextStyle.font
            annotation.alignment = resolvedTextStyle.alignment.native
            annotation.contents = text
            if kind == .note {
                annotation.interiorColor = noteBackgroundColor.withAlphaComponent(style.opacity)
                annotation.modificationDate = createdAt
                if let link, let url = URL(string: link) { annotation.action = PDFActionURL(url: url) }
            }
        }
        return annotation
    }

    func translated(by delta: CGSize) -> Self {
        var next = self
        next.points = points.map { CGPoint(x: $0.x + delta.width, y: $0.y + delta.height) }
        return next
    }

    func inlineTextSize(_ text: String, growsHorizontally: Bool) -> CGSize {
        let attributes: [NSAttributedString.Key: Any] = [.font: style.font]
        let sample = text.isEmpty ? " " : text
        let longestLine = sample.components(separatedBy: .newlines)
            .map { ($0 as NSString).size(withAttributes: attributes).width }.max() ?? 0
        let width = growsHorizontally ? min(bounds.width, max(8, ceil(longestLine) + 6)) : bounds.width
        let measured = (sample as NSString).boundingRect(
            with: CGSize(width: max(1, width - 4), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes
        )
        return CGSize(width: width, height: max(style.fontSize + 6, ceil(measured.height) + 6))
    }

    func resized(from original: CGRect, to target: CGRect) -> Self {
        var next = self
        next.points = points.map {
            CGPoint(x: original.width > 0 ? target.minX + ($0.x - original.minX) * target.width / original.width : target.midX,
                    y: original.height > 0 ? target.minY + ($0.y - original.minY) * target.height / original.height : target.midY)
        }
        return next
    }

    func contains(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        let distance = tolerance + style.width / 2
        guard annotationBounds.insetBy(dx: -distance, dy: -distance).contains(point) else { return false }
        if kind == .text || kind == .note || kind == .signature { return true }
        let outline = outlinePath
        if style.fillColor != nil, kind.hasFill, outline.contains(point) { return true }
        if kind == .arrow, arrowheadPaths.contains(where: {
            $0.path.contains(point) || $0.path.copy(strokingWithWidth: distance * 2, lineCap: .round,
                                                    lineJoin: .round, miterLimit: 2).contains(point)
        }) { return true }
        if kind.isInk || kind.hasEndpoints {
            let route = routedPoints
            return zip(route, route.dropFirst()).contains {
                Self.distance(from: point, toSegmentFrom: $0, to: $1) <= distance
            }
        }
        return outline.copy(strokingWithWidth: distance * 2, lineCap: .round,
                            lineJoin: .round, miterLimit: 2).contains(point)
    }

    private static func distance(from point: CGPoint, toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x, dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        let t = lengthSquared == 0 ? 0 : min(1, max(0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        return hypot(point.x - start.x - t * dx, point.y - start.y - t * dy)
    }
}

private final class StyledDrawingAnnotation: PDFAnnotation {
    private let drawing: PDFDrawing

    init(drawing: PDFDrawing) {
        self.drawing = drawing
        super.init(bounds: drawing.annotationBounds, forType: drawing.kind.subtype, withProperties: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        let origin = drawing.annotationBounds.origin
        drawing.translated(by: CGSize(width: bounds.minX - origin.x, height: bounds.minY - origin.y))
            .drawAppearance(in: context, portable: true)
    }
}

extension PDFDrawing {
    private var routedPoints: [CGPoint] {
        guard kind == .arrow, let first = points.first, let last = points.last else { return points }
        let dx = last.x - first.x, dy = last.y - first.y
        switch style.arrowRoute ?? .straight {
        case .straight:
            return points
        case .curved:
            let control = CGPoint(x: (first.x + last.x - dy * 0.45) / 2,
                                  y: (first.y + last.y + dx * 0.45) / 2)
            return (0...32).map { index in
                let t = CGFloat(index) / 32
                let u = 1 - t
                return CGPoint(x: u * u * first.x + 2 * t * u * control.x + t * t * last.x,
                               y: u * u * first.y + 2 * t * u * control.y + t * t * last.y)
            }
        case .elbow:
            let midX = (first.x + last.x) / 2
            let midY = (first.y + last.y) / 2
            if abs(dx) >= abs(dy) {
                return [first, CGPoint(x: midX, y: first.y), CGPoint(x: midX, y: last.y), last]
            }
            return [first, CGPoint(x: first.x, y: midY), CGPoint(x: last.x, y: midY), last]
        }
    }

    private var outlinePath: CGPath { path(rough: false) }

    private func path(rough: Bool) -> CGPath {
        let amplitude = rough ? (style.roughness ?? .clean).amplitude : 0
        if kind.isShape {
            let inset = min(style.width / 2 + (style.roughness ?? .clean).amplitude,
                            min(bounds.width, bounds.height) / 4)
            let rect = bounds.insetBy(dx: inset, dy: inset)
            let rounded = style.roundedEdges == true
            switch kind {
            case .rectangle, .note:
                let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                               CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
                return Self.polyline(corners, closed: true, rounded: rounded, amplitude: amplitude)
            case .diamond:
                let corners = [CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY),
                               CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.midY)]
                return Self.polyline(corners, closed: true, rounded: rounded, amplitude: amplitude)
            case .ellipse:
                if amplitude == 0 { return CGPath(ellipseIn: rect, transform: nil) }
                let samples = min(160, max(32, Int((rect.width + rect.height) / 3)))
                let edge = (0..<samples).map { index in
                    let angle = CGFloat(index) * 2 * .pi / CGFloat(samples)
                    let offset = sin(angle * 13) * amplitude * 0.65 + sin(angle * 21) * amplitude * 0.35
                    return CGPoint(x: rect.midX + cos(angle) * (rect.width / 2 + offset),
                                   y: rect.midY + sin(angle) * (rect.height / 2 + offset))
                }
                return Self.polyline(edge, closed: true, rounded: false, amplitude: 0)
            default: break
            }
        }
        return Self.polyline(routedPoints, closed: false,
                             rounded: style.roundedEdges == true || (kind == .arrow && style.arrowRoute == .elbow),
                             amplitude: amplitude)
    }

    private var arrowheadPaths: [(path: CGPath, filled: Bool)] {
        let route = routedPoints
        guard kind == .arrow, let first = route.first, let last = route.last else { return [] }
        let pairs = [(first, route.dropFirst().first { $0 != first }, style.startArrowhead ?? .none),
                     (last, route.dropLast().last { $0 != last }, style.endArrowhead ?? .filled)]
        return pairs.compactMap { tip, neighbor, head in
            guard head != .none, let neighbor else { return nil }
            let angle = atan2(tip.y - neighbor.y, tip.x - neighbor.x)
            let length = min(max(7, style.width * 4), max(1, hypot(last.x - first.x, last.y - first.y) / 2))
            let wings = [-CGFloat.pi / 6, CGFloat.pi / 6].map {
                CGPoint(x: tip.x - cos(angle + $0) * length, y: tip.y - sin(angle + $0) * length)
            }
            return (Self.polyline([wings[0], tip, wings[1]], closed: head == .filled, rounded: false, amplitude: 0),
                    head == .filled)
        }
    }

    func drawAppearance(in context: CGContext, hidingText: Bool = false, portable: Bool = false) {
        context.saveGState()
        defer { context.restoreGState() }
        if kind == .signature {
            guard let signaturePNG, let image = NSBitmapImageRep(data: signaturePNG)?.cgImage else { return }
            context.setAlpha(style.opacity)
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
            return
        }
        if kind == .note {
            context.setAlpha(style.opacity)
            // PDFKit drops nested transparency-form resources while serializing custom appearances.
            // Its annotation appearance uses direct paths; the interactive overlay retains the shadow.
            if !portable { context.beginTransparencyLayer(auxiliaryInfo: nil) }
            context.saveGState()
            if !portable {
                context.setShadow(offset: CGSize(width: 2, height: -2), blur: 1,
                                  color: NSColor.black.withAlphaComponent(0.18).cgColor)
            }
            context.addPath(path(rough: true))
            context.setFillColor(noteBackgroundColor.cgColor)
            context.fillPath()
            context.restoreGState()
            context.addPath(path(rough: true))
            context.setStrokeColor(noteBackgroundColor.blended(withFraction: 0.12, of: .black)!.cgColor)
            context.strokePath()
            context.addPath(path(rough: true))
            context.clip()
            let color = style.strokeColor.withAlphaComponent(1)
            if !hidingText {
                let textStyle = resolvedTextStyle
                drawNoteText(text, in: noteTextLayoutBounds(for: text), font: textStyle.font,
                             color: textStyle.strokeColor, background: noteTextBackgroundColor,
                             alignment: textStyle.alignment.native, context: context)
            }
            let textBounds = noteTextBounds
            let footer = CGRect(x: textBounds.minX, y: bounds.minY + 8,
                                width: textBounds.width, height: 15)
            drawNoteText(noteDateLabel, in: footer, font: .systemFont(ofSize: 10), color: color,
                         alignment: .right, context: context)
            if !portable { context.endTransparencyLayer() }
            return
        }
        if kind == .text {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = style.alignment.native
            let contents = NSAttributedString(string: text, attributes: [
                .font: style.font, .foregroundColor: style.strokeColor, .paragraphStyle: paragraph
            ])
            let setter = CTFramesetterCreateWithAttributedString(contents)
            let path = CGPath(rect: bounds.insetBy(dx: 2, dy: 2), transform: nil)
            context.textMatrix = .identity
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), path, nil), context)
            return
        }
        if kind.hasFill, let fill = style.fillColor, kind.isShape || points.count > 2 {
            context.addPath(outlinePath)
            context.setFillColor(fill.cgColor)
            context.fillPath()
        }
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setFillColor(style.strokeColor.cgColor)
        context.setLineWidth(style.width)
        context.setLineCap(kind == .line && style.roundedEdges != true ? .butt : .round)
        context.setLineJoin(style.roundedEdges == true ? .round : .miter)
        if kind == .pen, style.variablePressure == true {
            context.addPath(pressureOutline)
            context.fillPath()
        } else {
            context.setLineDash(phase: 0, lengths: (style.strokePattern ?? .solid).dashLengths(width: style.width))
            context.addPath(path(rough: true))
            context.strokePath()
        }
        context.setLineDash(phase: 0, lengths: [])
        for head in arrowheadPaths {
            context.addPath(head.path)
            if head.filled { context.fillPath() } else { context.strokePath() }
        }
    }

    private func drawNoteText(_ text: String, in rect: CGRect, font: NSFont, color: NSColor,
                              background: NSColor? = nil, alignment: NSTextAlignment, context: CGContext) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        let contents = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph
        ])
        let setter = CTFramesetterCreateWithAttributedString(contents)
        context.textMatrix = .identity
        let frame = CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: rect, transform: nil), nil)
        if let background {
            let lines = CTFrameGetLines(frame) as! [CTLine]
            var origins = [CGPoint](repeating: .zero, count: lines.count)
            CTFrameGetLineOrigins(frame, CFRange(), &origins)
            context.setFillColor(background.cgColor)
            for (index, line) in lines.enumerated() {
                var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                context.fill(CGRect(x: rect.minX + origins[index].x, y: rect.minY + origins[index].y - descent,
                                    width: width, height: ascent + descent + leading))
            }
        }
        CTFrameDraw(frame, context)
    }

    private var pressureOutline: CGPath {
        let path = CGMutablePath()
        let radii = points.indices.map { index in
            let sample = pressureSamples.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            let t = CGFloat(index) / CGFloat(max(1, points.count - 1))
            return style.width * 0.5 * (sample ?? (0.4 + 0.6 * sin(t * .pi)))
        }
        for index in points.indices {
            let point = points[index]
            let radius = radii[index]
            path.move(to: CGPoint(x: point.x + radius, y: point.y))
            path.addArc(center: point, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
            path.closeSubpath()
            guard index > 0 else { continue }
            let previous = points[index - 1]
            let dx = point.x - previous.x, dy = point.y - previous.y
            let length = hypot(dx, dy)
            guard length > 0 else { continue }
            let priorRadius = radii[index - 1]
            let nx = -dy / length, ny = dx / length
            path.move(to: CGPoint(x: previous.x + nx * priorRadius, y: previous.y + ny * priorRadius))
            path.addLine(to: CGPoint(x: previous.x - nx * priorRadius, y: previous.y - ny * priorRadius))
            path.addLine(to: CGPoint(x: point.x - nx * radius, y: point.y - ny * radius))
            path.addLine(to: CGPoint(x: point.x + nx * radius, y: point.y + ny * radius))
            path.closeSubpath()
        }
        return path
    }

    private static func polyline(_ points: [CGPoint], closed: Bool, rounded: Bool, amplitude: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first, let last = points.last else { return path }
        var previous = first
        if closed && rounded { previous = cornerPoint(first, toward: last) }
        path.move(to: previous)
        let indices = closed ? Array(points.indices) + [0] : Array(points.indices.dropFirst())
        for (step, index) in indices.enumerated() {
            let point = points[index]
            let isCorner = rounded && (closed || index < points.count - 1)
            let incoming = isCorner ? cornerPoint(point, toward: points[(index + points.count - 1) % points.count]) : point
            addEdge(to: path, from: previous, to: incoming, amplitude: amplitude, phase: CGFloat(index))
            if isCorner && (!closed || step < indices.count - 1) {
                let outgoing = cornerPoint(point, toward: points[(index + 1) % points.count])
                path.addQuadCurve(to: outgoing, control: point)
                previous = outgoing
            } else {
                previous = incoming
            }
        }
        if closed { path.closeSubpath() }
        return path
    }

    private static func cornerPoint(_ corner: CGPoint, toward neighbor: CGPoint) -> CGPoint {
        let dx = neighbor.x - corner.x, dy = neighbor.y - corner.y
        let length = hypot(dx, dy)
        guard length > 0 else { return corner }
        let t = min(0.25, 10 / length)
        return CGPoint(x: corner.x + dx * t, y: corner.y + dy * t)
    }

    private static func addEdge(to path: CGMutablePath, from start: CGPoint, to end: CGPoint,
                                amplitude: CGFloat, phase: CGFloat) {
        let dx = end.x - start.x, dy = end.y - start.y
        let length = hypot(dx, dy)
        if amplitude > 0 && length > 0 {
            let samples = min(128, max(2, Int(ceil(length / 6))))
            for index in 1..<samples {
                let t = CGFloat(index) / CGFloat(samples)
                let offset = sin(t * length / 5 + phase) * sin(t * .pi) * amplitude
                path.addLine(to: CGPoint(x: start.x + dx * t - dy / length * offset,
                                         y: start.y + dy * t + dx / length * offset))
            }
        }
        path.addLine(to: end)
    }
}

@Observable
final class PDFDrawingSession {
    struct TextEdit: Identifiable {
        let id = UUID()
        let page: PDFPage
        var drawing: PDFDrawing
        let isNew: Bool
        let original: PDFDrawing?

        init(page: PDFPage, drawing: PDFDrawing, isNew: Bool) {
            self.page = page
            self.drawing = drawing
            self.isNew = isNew
            original = isNew ? nil : drawing
        }
    }

    var pendingSignature: Data?
    var colorPreview: [PDFDrawing] = []
    var colorPreviewTextStyle: PDFDrawing.Style?
    var previewCancellation = UUID()
    var enabled = false
    var tool: PDFDrawingTool = .select
    var keepTool = false
    var styles: [PDFDrawing.Kind: PDFDrawing.Style] = [:]
    private(set) var lastStyleKind: PDFDrawing.Kind = .pen
    var selectedPage: PDFPage?
    var selection: [PDFDrawing] = []
    var textEdit: TextEdit?
    var textDraft = ""
    var textFrame: CGRect?
    var textScale: CGFloat = 1
    var focusCanvas = UUID()

    var isEditingNoteText: Bool { textEdit?.drawing.kind == .note }

    func updateNoteTextStyle(_ style: PDFDrawing.Style) {
        guard isEditingNoteText else { return }
        textEdit?.drawing.textStyle = style
    }

    var inspectorKind: PDFDrawing.Kind? {
        if let edit = textEdit { return edit.drawing.kind }
        if let kind = tool.kind { return kind }
        guard let kind = selection.first?.kind,
              selection.allSatisfy({ $0.kind == kind }) else { return nil }
        return kind
    }

    func style(for kind: PDFDrawing.Kind) -> PDFDrawing.Style {
        styles[kind] ?? .standard(for: kind)
    }

    func select(_ drawings: [PDFDrawing], on page: PDFPage?) {
        guard selection != drawings || selectedPage !== page else { return }
        colorPreview = []
        selection = drawings
        selectedPage = drawings.isEmpty ? nil : page
    }

    func choose(_ next: PDFDrawingTool) {
        pendingSignature = nil
        if next != .select { select([], on: nil) }
        if let kind = next.kind { lastStyleKind = kind }
        tool = next
        focusCanvas = UUID()
    }

    func cancelTextEdit() {
        textEdit = nil
        colorPreviewTextStyle = nil
        textDraft = ""
        textFrame = nil
        focusCanvas = UUID()
    }

    func cancelDrafts() {
        cancelTextEdit()
        pendingSignature = nil
        colorPreview = []
        select([], on: nil)
        previewCancellation = UUID()
    }

    func close() {
        pendingSignature = nil
        colorPreview = []
        colorPreviewTextStyle = nil
        previewCancellation = UUID()
        enabled = false
        tool = .select
        select([], on: nil)
    }

    func finishPlacement(of kind: PDFDrawing.Kind) {
        if !kind.isInk && !keepTool { tool = .select }
    }
}

extension PDFDrawingSession {
    func makeDuplicates(in area: CGRect) -> [PDFDrawing] {
        let bounds = selection.reduce(CGRect.null) { $0.union($1.bounds) }
        let dx = max(0, min(12, area.maxX - bounds.maxX))
        let dy = min(0, max(-12, area.minY - bounds.minY))
        return selection.map {
            var copy = $0.translated(by: CGSize(width: dx, height: dy))
            copy.id = UUID()
            return copy
        }
    }

    func restoreSelection() {
        guard let page = selectedPage else { return }
        let ids = Set(selection.map(\.id))
        select(page.annotations.compactMap { annotation in
            guard let id = PDFDrawing.id(of: annotation), ids.contains(id) else { return nil }
            return PDFDrawing.read(annotation)
        }, on: page)
    }
}
