import Foundation
import PDFKit

nonisolated struct HistoryOperation: Codable, Sendable {
    struct Rotation: Codable, Sendable { let page: Int; let before: Int; let after: Int }
    struct Change: Codable, Sendable {
        let page: Int
        let id: String
        let before: AnnotationSnapshot?
        let after: AnnotationSnapshot?
        let beforeIndex: Int?
        let afterIndex: Int?
    }
    var rotations: [Rotation] = []
    var changes: [Change] = []
    var affectedPages: [Int] { Set(rotations.map(\.page) + changes.map(\.page)).sorted() }
    var estimatedBytes: Int { changes.reduce(128) { $0 + ($1.before?.estimatedBytes ?? 0) + ($1.after?.estimatedBytes ?? 0) } }
    func apply(to document: PDFDocument, source: PDFDocument, reverse: Bool = false) throws {
        try PreparedHistoryMutation([self], document: document, source: source, reverse: reverse).apply()
    }
}

/// A synchronous, executor-confined plan. Preparing a replay never mutates its target PDF.
nonisolated struct PreparedHistoryMutation {
    private struct PageChange {
        let page: PDFPage
        var rotation: Int?
        var annotations: [PDFAnnotation]?
    }

    private let pages: [Int: PageChange]

    init(_ operations: [HistoryOperation], document: PDFDocument, source: PDFDocument, reverse: Bool) throws {
        var prepared: [Int: PageChange] = [:]
        func change(at index: Int) throws -> PageChange {
            if let cached = prepared[index] { return cached }
            guard index >= 0, index < document.pageCount, let page = document.page(at: index) else { throw HistoryFailure.invalid }
            return PageChange(page: page)
        }
        for operation in operations {
            for rotation in operation.rotations {
                var target = try change(at: rotation.page)
                let expected = reverse ? rotation.after : rotation.before
                let actual = target.rotation ?? target.page.rotation
                guard (actual % 360 - expected % 360) % 360 == 0 else { throw HistoryFailure.invalid }
                target.rotation = reverse ? rotation.before : rotation.after
                prepared[rotation.page] = target
            }
            for (index, changes) in Dictionary(grouping: operation.changes, by: \.page) {
                var target = try change(at: index)
                let old = target.annotations ?? target.page.annotations
                let ids = Set(changes.map(\.id))
                guard ids.count == changes.count else { throw HistoryFailure.invalid }
                var next: [PDFAnnotation] = [], comments: [(Int, PDFAnnotation)] = []
                var existing = Set<String>()
                var documentIndex = 0
                for annotation in old {
                    if HistoryCodec.isComment(annotation) { comments.append((documentIndex, annotation)) }
                    else {
                        let identity = HistoryCodec.identity(annotation)
                        if ids.contains(identity) { existing.insert(identity) }
                        else { next.append(annotation) }
                        documentIndex += 1
                    }
                }
                func position(_ change: HistoryOperation.Change) -> Int {
                    (reverse ? change.beforeIndex : change.afterIndex) ?? Int.max
                }
                for change in changes.sorted(by: { position($0) < position($1) }) {
                    let expected = reverse ? change.after : change.before
                    guard existing.contains(change.id) == (expected != nil) else { throw HistoryFailure.invalid }
                    guard let snapshot = reverse ? change.before : change.after else { continue }
                    let annotation = try snapshot.make(source: source)
                    annotation.setValue(change.id, forAnnotationKey: HistoryCodec.identityKey)
                    next.insert(annotation, at: min(max(0, position(change)), next.count))
                }
                for (offset, item) in comments.enumerated() {
                    next.insert(item.1, at: min(item.0 + offset, next.count))
                }
                target.annotations = next
                prepared[index] = target
            }
        }
        pages = prepared
    }

    func apply() {
        for change in pages.values {
            if let rotation = change.rotation { change.page.rotation = rotation }
            if let annotations = change.annotations {
                let old = change.page.annotations
                let prefix = zip(old, annotations).prefix { $0.0 === $0.1 }.count
                old.dropFirst(prefix).forEach(change.page.removeAnnotation)
                annotations.dropFirst(prefix).forEach(change.page.addAnnotation)
            }
        }
    }
}

nonisolated enum AnnotationSnapshot: Codable, Sendable {
    case drawing(PDFDrawing)
    case markup(MarkupSnapshot)
    case source(page: Int, ordinal: Int)
    case native(Data)
    case drawingResource(PDFDrawing, String)
    case nativeResource(String)
    var estimatedBytes: Int {
        switch self {
        case .drawing(let drawing): return drawing.points.count * 32 + drawing.text.utf8.count + (drawing.signaturePNG?.count ?? 0) + 1024
        case .native(let data): return data.count
        default: return 1024
        }
    }
    func make(source: PDFDocument) throws -> PDFAnnotation {
        let result: PDFAnnotation?
        switch self {
        case .drawing(let drawing): result = drawing.makeAnnotation()
        case .markup(let markup): result = markup.make()
        case .source(let page, let ordinal):
            let annotations = source.page(at: page)?.annotations ?? []
            result = annotations.indices.contains(ordinal) ? annotations[ordinal].copy() as? PDFAnnotation : nil
        case .drawingResource, .nativeResource: throw HistoryFailure.invalid
        case .native(let data): result = PDFDocument(data: data)?.page(at: 0)?.annotations.first?.copy() as? PDFAnnotation
        }
        guard let result else { throw HistoryFailure.invalid }
        return result
    }
}

nonisolated struct MarkupSnapshot: Codable, Sendable {
    let type: String
    let bounds: CGRect
    let rgba: [CGFloat]
    let name: String?
    let points: [CGPoint]
    let paths: [[CGPoint]]
    let width: CGFloat
    let display: Bool
    let print: Bool
    init(_ annotation: PDFAnnotation) {
        type = annotation.type ?? "Highlight"
        bounds = annotation.bounds
        let color = (PDFMarkup.highlightColor(for: annotation, dark: false) ?? annotation.color).usingColorSpace(.deviceRGB) ?? .black
        rgba = [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
        name = annotation.value(forAnnotationKey: .name) as? String
        points = (annotation.quadrilateralPoints ?? []).map(\.pointValue)
        paths = (annotation.paths ?? []).map { path in
            (0..<path.elementCount).compactMap { index in
                var points = [NSPoint](repeating: .zero, count: 3)
                let kind = path.element(at: index, associatedPoints: &points)
                return kind == .moveTo || kind == .lineTo ? points[0] : nil
            }
        }
        width = annotation.border?.lineWidth ?? 1
        display = annotation.shouldDisplay
        print = annotation.shouldPrint
    }
    func make() -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: bounds, forType: PDFAnnotationSubtype(rawValue: "/" + type), withProperties: nil)
        annotation.color = NSColor(srgbRed: rgba[0], green: rgba[1], blue: rgba[2], alpha: rgba[3])
        if let name { annotation.setValue(name, forAnnotationKey: .name) }
        annotation.quadrilateralPoints = points.map(NSValue.init(point:))
        let border = PDFBorder(); border.lineWidth = width; annotation.border = border
        for points in paths {
            let path = NSBezierPath()
            if let first = points.first { path.move(to: first); points.dropFirst().forEach(path.line(to:)) }
            annotation.add(path)
        }
        annotation.shouldDisplay = display
        annotation.shouldPrint = print
        return annotation
    }
}

nonisolated enum HistoryCodec {
    static let identityKey = PDFAnnotationKey(rawValue: "/GyrusHistoryIdentity")
    static func isComment(_ annotation: PDFAnnotation) -> Bool {
        PDFDrawing.id(of: annotation) == nil && (annotation.type == "Text" || PDFMarkup.commentText(in: annotation) != nil)
    }
    static func identity(_ annotation: PDFAnnotation) -> String {
        if let id = annotation.value(forAnnotationKey: identityKey) as? String { return id }
        if let id = PDFDrawing.id(of: annotation) { return "drawing-" + id.uuidString }
        return annotation.value(forAnnotationKey: .name) as? String ?? ""
    }
    static func tag(_ document: PDFDocument) {
        var seen = Set<String>()
        for index in 0..<document.pageCount {
            for (ordinal, annotation) in (document.page(at: index)?.annotations ?? []).enumerated() {
                let current = identity(annotation)
                var id = current.isEmpty || seen.contains(current) ? "source-\(index)-\(ordinal)" : current
                if seen.contains(id) { id = "native-\(index)-\(ordinal)-" + current }
                seen.insert(id)
                annotation.setValue(id, forAnnotationKey: identityKey)
            }
        }
    }
    static func snapshot(_ annotation: PDFAnnotation) -> AnnotationSnapshot {
        if let drawing = PDFDrawing.read(annotation) { return .drawing(drawing) }
        let id = identity(annotation)
        let parts = id.split(separator: "-")
        if parts.count == 3, parts[0] == "source", let page = Int(parts[1]), let ordinal = Int(parts[2]) {
            return .source(page: page, ordinal: ordinal)
        }
        return .markup(MarkupSnapshot(annotation))
    }
    static func render(_ history: DocumentHistory) throws -> PDFDocument {
        let entries = (history.retired ?? []) + Array(history.entries.prefix(history.cursor))
        let checkpoint = history.checkpointState.flatMap { state in entries.firstIndex { $0.resultDigest == state } }
        let bytes = checkpoint != nil ? history.checkpointData ?? history.baseline : history.baseline
        guard let document = PDFDocument(data: bytes), let source = PDFDocument(data: history.sourceBaseline ?? history.baseline) else { throw HistoryFailure.invalid }
        tag(document)
        let remaining = checkpoint != nil && history.checkpointData != nil ? Array(entries.dropFirst(checkpoint! + 1)) : entries
        let operations = try remaining.map { entry in
            guard let operation = entry.operation else { throw HistoryFailure.invalid }
            return operation
        }
        try PreparedHistoryMutation(operations, document: document, source: source, reverse: false).apply()
        return document
    }
    static func materialize(_ history: DocumentHistory) throws -> Data {
        let span = HistoryInstrumentation.begin("PDFMaterialization")
        defer { HistoryInstrumentation.end("PDFMaterialization", span) }
        return try encode(render(history))
    }
    static func encode(_ document: PDFDocument) throws -> Data {
        let span = HistoryInstrumentation.begin("PDFSerialization")
        defer { HistoryInstrumentation.end("PDFSerialization", span) }
        guard let data = document.dataRepresentation() else { throw HistoryFailure.invalid }
        return data
    }
    private static func manifest(_ document: PDFDocument) throws -> [Data] {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try (0..<document.pageCount).flatMap { index -> [Data] in
            guard let page = document.page(at: index) else { throw HistoryFailure.invalid }
            return [try encoder.encode(page.rotation)] + (try page.annotations.filter { !isComment($0) }.map { annotation in
                if let drawing = PDFDrawing.read(annotation) { return try encoder.encode(drawing) }
                return try encoder.encode(MarkupSnapshot(annotation))
            })
        }
    }
    static func migrate(_ old: DocumentHistory) throws -> DocumentHistory {
        guard old.entries.contains(where: { $0.operation == nil }) else {
            var value = old
            if value.baselineDigest == nil { value.baselineDigest = ImageDocumentIO.digest(value.baseline) }
            return value
        }
        guard var before = PDFDocument(data: old.baseline) else { throw HistoryFailure.invalid }
        var result = DocumentHistory(baseline: old.baseline, savedDigest: "legacy-unreachable-" + old.savedDigest,
                                     baselineDigest: UUID().uuidString)
        result.sourceBaseline = old.baseline
        let saved = old.savedPosition
        if saved == 0 { result.savedDigest = result.baselineDigest! }
        var bytes = old.baseline
        guard let verifier = PDFDocument(data: old.baseline), let source = PDFDocument(data: old.baseline) else { throw HistoryFailure.invalid }
        tag(verifier)
        for (index, entry) in old.entries.enumerated() {
            guard let delta = entry.delta else { throw HistoryFailure.invalid }
            bytes = try delta.apply(to: bytes)
            guard let after = PDFDocument(data: bytes) else { throw HistoryFailure.invalid }
            tag(before); tag(after)
            var operation = HistoryOperation()
            for pageIndex in 0..<before.pageCount {
                guard let a = before.page(at: pageIndex), let b = after.page(at: pageIndex) else { throw HistoryFailure.invalid }
                if a.rotation != b.rotation { operation.rotations.append(.init(page: pageIndex, before: a.rotation, after: b.rotation)) }
                let left = a.annotations.filter { !isComment($0) }
                let right = b.annotations.filter { !isComment($0) }
                let ids = Set(left.map(identity)).union(right.map(identity))
                for id in ids {
                    let ai = left.firstIndex { identity($0) == id }, bi = right.firstIndex { identity($0) == id }
                    let av = ai.map { left[$0] }, bv = bi.map { right[$0] }
                    let aKey = av.map { String(describing: PDFDrawing.read($0)) + String(describing: MarkupSnapshot($0)) }
                    let bKey = bv.map { String(describing: PDFDrawing.read($0)) + String(describing: MarkupSnapshot($0)) }
                    guard ai != bi || aKey != bKey else { continue }
                    func preserved(_ annotation: PDFAnnotation?) -> AnnotationSnapshot? {
                        guard let annotation else { return nil }
                        if let drawing = PDFDrawing.read(annotation) { return .drawing(drawing) }
                        let carrier = PDFDocument(); let page = PDFPage()
                        if let copy = annotation.copy() as? PDFAnnotation { page.addAnnotation(copy) }
                        carrier.insert(page, at: 0)
                        return carrier.dataRepresentation().map(AnnotationSnapshot.native)
                    }
                    operation.changes.append(.init(page: pageIndex, id: id, before: preserved(av), after: preserved(bv), beforeIndex: ai, afterIndex: bi))
                }
            }
            try operation.apply(to: verifier, source: source)
            guard try manifest(verifier) == manifest(after) else { throw HistoryFailure.storage("Legacy history verification failed; original recovery files were preserved.") }
            result.entries.append(HistoryAction(id: entry.id, title: entry.title, page: entry.page, date: entry.date,
                operation: operation, beforeState: result.entries.last?.resultDigest ?? result.baselineDigest,
                sequence: index + 1, resultDigest: UUID().uuidString))
            result.lastSequence = index + 1
            if saved == index + 1 { result.savedDigest = result.entries.last!.resultDigest! }
            before = after
        }
        result.cursor = old.cursor
        return result
    }
}
