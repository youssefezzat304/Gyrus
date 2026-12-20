import Foundation
import PDFKit

/// Values in the timeline contain session IDs and immutable snapshots. Native instances are
/// resolved or independently materialized on the main actor during transaction execution.
struct PDFTransaction {
    struct Rotation {
        let page: UUID
        let before: Int
        let after: Int
    }
    struct Comment {
        let page: UUID
        let annotation: UUID
        let field: PDFMarkup.CommentField
        let before: String?
        let after: String?
    }
    struct AnnotationChange {
        struct Slot {
            let index: Int
            // Nil snapshot denotes an ordering-only change of the same live annotation.
            let snapshot: AnnotationSnapshot?
        }
        let id: UUID
        let before: Slot?
        let after: Slot?
    }
    struct PageChanges {
        let page: UUID
        let annotations: [AnnotationChange]
    }
    var rotations: [Rotation] = []
    var comments: [Comment] = []
    var pages: [PageChanges] = []

    var isEmpty: Bool { rotations.isEmpty && comments.isEmpty && pages.isEmpty }
    var retainedBytes: Int {
        256 + rotations.count * 64 + comments.reduce(0) { $0 + 128 + ($1.before?.utf8.count ?? 0) + ($1.after?.utf8.count ?? 0) }
        + pages.reduce(0) { total, page in
            total + 128 + page.annotations.reduce(0) { $0 + 128 + ($1.before?.snapshot?.bytes ?? 0) + ($1.after?.snapshot?.bytes ?? 0) }
        }
    }
}

/// Native annotations are encoded into immutable, detached resources. Every restoration
/// decodes a fresh annotation, so subsequent PDFKit edits cannot modify a historical payload.
struct AnnotationSnapshot {
    private enum NativeResource {
        case archive(Data)
        case properties(Data, CGRect, String)
        case pdf(Data)

        var bytes: Int {
            switch self { case .archive(let data), .properties(let data, _, _), .pdf(let data): data.count }
        }
        func make() throws -> PDFAnnotation {
            switch self {
            case .archive(let data):
                let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
                decoder.requiresSecureCoding = false
                decoder.decodingFailurePolicy = .setErrorAndReturn
                defer { decoder.finishDecoding() }
                guard let annotation = decoder.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? PDFAnnotation else {
                    throw TransactionFailure.invalidResource
                }
                annotation.page = nil
                return annotation
            case .properties(let data, let bounds, let subtype):
                let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
                decoder.requiresSecureCoding = false
                decoder.decodingFailurePolicy = .setErrorAndReturn
                defer { decoder.finishDecoding() }
                guard let properties = decoder.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? [AnyHashable: Any] else {
                    throw TransactionFailure.invalidResource
                }
                return PDFAnnotation(bounds: bounds, forType: PDFAnnotationSubtype(rawValue: "/" + subtype), withProperties: properties)
            case .pdf(let data):
                guard let document = PDFDocument(data: data), let annotation = document.page(at: 0)?.annotations.first,
                      let copy = annotation.copy() as? PDFAnnotation else { throw TransactionFailure.invalidResource }
                copy.page = nil
                return copy
            }
        }
    }

    private let drawing: PDFDrawing?
    private let comment: String?
    private let display: Bool
    private let print: Bool
    private let native: NativeResource?
    private let nativeHadAppearance: Bool
    let bytes: Int

    init(_ annotation: PDFAnnotation, displayed: Bool) throws {
        display = displayed
        print = annotation.shouldPrint
        comment = PDFMarkup.commentText(in: annotation)
        nativeHadAppearance = annotation.hasAppearanceStream
        if let value = PDFDrawing.read(annotation) {
            drawing = value
            native = nil
            bytes = Self.estimate(annotation)
        } else {
            drawing = nil
            guard let copy = annotation.copy() as? PDFAnnotation, copy !== annotation else { throw TransactionFailure.invalidResource }
            copy.page = nil
            copy.shouldDisplay = displayed
            let resource: NativeResource
            if !copy.hasAppearanceStream, let subtype = copy.type,
               let data = try? NSKeyedArchiver.archivedData(withRootObject: copy.annotationKeyValues, requiringSecureCoding: false),
               let restored = try? NativeResource.properties(data, copy.bounds, subtype).make(), Self.equivalent(copy, restored) {
                resource = .properties(data, copy.bounds, subtype)
            } else if let archive = try? NSKeyedArchiver.archivedData(withRootObject: copy, requiringSecureCoding: false),
               let restored = try? NativeResource.archive(archive).make(), Self.equivalent(copy, restored) {
                resource = .archive(archive)
            } else {
                let carrier = PDFDocument()
                let page = PDFPage()
                carrier.insert(page, at: 0)
                page.addAnnotation(copy)
                guard let data = carrier.dataRepresentation(), let restored = try? NativeResource.pdf(data).make(),
                      Self.equivalent(copy, restored) else { throw TransactionFailure.invalidResource }
                resource = .pdf(data)
            }
            // Validate against the source as well, so an incomplete PDFKit copy cannot silently
            // remove appearance streams, custom properties, or annotation metadata.
            let restored = try resource.make()
            guard Self.equivalent(annotation, restored, compareDisplay: false) else { throw TransactionFailure.invalidResource }
            native = resource
            bytes = resource.bytes + 1024
        }
    }

    static func estimate(_ annotation: PDFAnnotation) -> Int {
        if let drawing = PDFDrawing.read(annotation) {
            return 1024 + drawing.points.count * 32 + drawing.text.utf8.count + (drawing.signaturePNG?.count ?? 0) + (PDFMarkup.commentText(in: annotation)?.utf8.count ?? 0)
        }
        return 4096
    }

    private static func equivalent(_ first: PDFAnnotation, _ second: PDFAnnotation, compareDisplay: Bool = true, ignoreAppearance: Bool = false) -> Bool {
        guard first.type == second.type, first.bounds == second.bounds, first.contents == second.contents,
              first.shouldPrint == second.shouldPrint, !compareDisplay || first.shouldDisplay == second.shouldDisplay,
              ignoreAppearance || first.hasAppearanceStream == second.hasAppearanceStream || !first.hasAppearanceStream,
              first.modificationDate == second.modificationDate, first.userName == second.userName else { return false }
        // PDFKit supplies a deep copy of its annotation dictionary. The page link is assigned by
        // the adapter, display flags are validated separately, and Gyrus highlight color is a view preference.
        func properties(_ annotation: PDFAnnotation) -> [AnyHashable: Any] {
            let transient = ["/P", "P", "/F", "F", "/Parent", "Parent"]
            return annotation.annotationKeyValues.filter { key, _ in
                let name = (key.base as? PDFAnnotationKey)?.rawValue ?? String(describing: key)
                if transient.contains(name) { return false }
                if ["/C", "C"].contains(name), PDFMarkup.highlightColor(for: annotation, dark: false) != nil { return false }
                if ["/AP", "AP"].contains(name), (ignoreAppearance || !first.hasAppearanceStream) { return false }
                return true
            }
        }
        return NSDictionary(dictionary: properties(first)).isEqual(to: properties(second))
    }

    func matches(_ annotation: PDFAnnotation) -> Bool {
        guard annotation.shouldDisplay == display, annotation.shouldPrint == print else { return false }
        if let drawing { return PDFDrawing.read(annotation) == drawing && PDFMarkup.commentText(in: annotation) == comment }
        guard let native, let expected = try? native.make() else { return false }
        return Self.equivalent(expected, annotation, compareDisplay: false, ignoreAppearance: !nativeHadAppearance)
    }

    func make() throws -> PDFAnnotation {
        let result: PDFAnnotation?
        if let drawing { result = drawing.makeAnnotation(comment: comment) }
        else { result = try native?.make() }
        guard let result else { throw TransactionFailure.invalidResource }
        result.shouldDisplay = display
        result.shouldPrint = print
        return result
    }
}

enum TransactionFailure: LocalizedError, Equatable {
    case invalidResource, invalidTransition, verification, rollback, busy, memory

    var errorDescription: String? {
        switch self {
        case .invalidResource: "The annotation could not be preserved for undo."
        case .invalidTransition: "A required document object or its expected state is unavailable."
        case .verification: "The document modification could not be verified. Your previous state was restored."
        case .rollback: "The previous document state could not be verified. Editing and saving are blocked. Reload the document or close it."
        case .busy: "Another document operation is in progress."
        case .memory: "The operation exceeds the available temporary History memory."
        }
    }
}

final class PDFKitAdapter {
    private final class Identity<Object: AnyObject> {
        weak var object: Object?
        let id: UUID
        init(_ object: Object, id: UUID = UUID()) { self.object = object; self.id = id }
    }
    private var pageIDs: [ObjectIdentifier: Identity<PDFPage>] = [:]
    private var pagesByID: [UUID: Identity<PDFPage>] = [:]
    private var annotations: [ObjectIdentifier: Identity<PDFAnnotation>] = [:]
    private var operationsSincePrune = 0

    func reset() { pageIDs.removeAll(); pagesByID.removeAll(); annotations.removeAll(); operationsSincePrune = 0 }

    func pageID(_ page: PDFPage) -> UUID {
        let key = ObjectIdentifier(page)
        if let identity = pageIDs[key], identity.object === page { return identity.id }
        let identity = Identity(page)
        pageIDs[key] = identity
        pagesByID[identity.id] = identity
        return identity.id
    }

    func annotationID(_ annotation: PDFAnnotation) -> UUID {
        let key = ObjectIdentifier(annotation)
        if let identity = annotations[key], identity.object === annotation { return identity.id }
        let identity = Identity(annotation)
        annotations[key] = identity
        return identity.id
    }

    func bind(_ annotation: PDFAnnotation, to id: UUID) {
        annotations[ObjectIdentifier(annotation)] = Identity(annotation, id: id)
    }

    private func knownID(_ annotation: PDFAnnotation) -> UUID? {
        guard let identity = annotations[ObjectIdentifier(annotation)], identity.object === annotation else { return nil }
        return identity.id
    }

    func prune() {
        operationsSincePrune += 1
        guard operationsSincePrune >= 64 else { return }
        operationsSincePrune = 0
        annotations = annotations.filter { $0.value.object != nil }
        pageIDs = pageIDs.filter { $0.value.object != nil }
        pagesByID = pagesByID.filter { $0.value.object != nil }
    }

    private func page(_ id: UUID, document: PDFDocument) throws -> PDFPage {
        guard let page = pagesByID[id]?.object, page.document === document else {
            throw TransactionFailure.invalidTransition
        }
        return page
    }

    /// Converts the affected annotations and their exact before/after positions into deltas.
    func changes(on page: PDFPage, next: [PDFAnnotation], replacing: [(PDFAnnotation, PDFAnnotation)],
                 affected: [PDFAnnotation], displayed: (PDFAnnotation) -> Bool) throws -> PDFTransaction.PageChanges? {
        let previous = page.annotations
        let allocation = affected.reduce(0) { $0 + AnnotationSnapshot.estimate($1) }
        guard DocumentSessions.shared.canPrepare(allocation) else { throw TransactionFailure.memory }
        for (old, new) in replacing { bind(new, to: annotationID(old)) }
        let ids = Set(affected.map(annotationID))
        func slots(_ annotations: [PDFAnnotation]) -> [UUID: (Int, PDFAnnotation)] {
            var result: [UUID: (Int, PDFAnnotation)] = [:]
            for (index, annotation) in annotations.enumerated() {
                if let id = knownID(annotation), ids.contains(id) { result[id] = (index, annotation) }
            }
            return result
        }
        let before = slots(previous)
        let after = slots(next)
        var changes: [PDFTransaction.AnnotationChange] = []
        for id in ids {
            let old = before[id]
            let new = after[id]
            let same = old?.1 === new?.1
            if same, old?.0 == new?.0 { continue }
            let oldSlot = try old.map { index, annotation in
                PDFTransaction.AnnotationChange.Slot(index: index, snapshot: same ? nil : try AnnotationSnapshot(annotation, displayed: displayed(annotation)))
            }
            let newSlot = try new.map { index, annotation in
                PDFTransaction.AnnotationChange.Slot(index: index, snapshot: same ? nil : try AnnotationSnapshot(annotation, displayed: displayed(annotation)))
            }
            changes.append(.init(id: id, before: oldSlot, after: newSlot))
        }
        return changes.isEmpty ? nil : .init(page: pageID(page), annotations: changes)
    }

    struct Prepared {
        struct Page {
            let page: PDFPage
            let before: [PDFAnnotation]
            let after: [PDFAnnotation]
            let beforeStates: [(PDFAnnotation, AnnotationSnapshot)]
            let afterStates: [(PDFAnnotation, AnnotationSnapshot)]
        }
        struct Rotation {
            let page: PDFPage
            let before: Int
            let after: Int
        }
        struct Comment {
            let annotation: PDFAnnotation
            let field: PDFMarkup.CommentField
            let before: String?
            let after: String?
        }
        var pages: [Page] = []
        var rotations: [Rotation] = []
        var comments: [Comment] = []

        func apply(reverse: Bool, fault: ((String) throws -> Void)? = nil) throws {
            for change in pages {
                let target = reverse ? change.before : change.after
                let current = change.page.annotations
                let prefix = zip(current, target).prefix { $0.0 === $0.1 }.count
                current.dropFirst(prefix).forEach(change.page.removeAnnotation)
                target.dropFirst(prefix).forEach(change.page.addAnnotation)
                try fault?("annotations")
            }
            for change in rotations {
                change.page.rotation = reverse ? change.before : change.after
                try fault?("rotation")
            }
            for change in comments {
                guard change.field.set(reverse ? change.before : change.after, on: change.annotation) else {
                    throw TransactionFailure.verification
                }
                try fault?("comment")
            }
            guard verify(reverse: reverse) else { throw TransactionFailure.verification }
        }

        func verify(reverse: Bool) -> Bool {
            pages.allSatisfy { change in
                let expected = reverse ? change.before : change.after
                let actual = change.page.annotations
                let states = reverse ? change.beforeStates : change.afterStates
                return actual.count == expected.count && zip(actual, expected).allSatisfy { $0.0 === $0.1 }
                    && states.allSatisfy { annotation, snapshot in snapshot.matches(annotation) }
            } && rotations.allSatisfy { $0.page.rotation == (reverse ? $0.before : $0.after) }
            && comments.allSatisfy { $0.field.value(in: $0.annotation) == (reverse ? $0.before : $0.after) }
        }
    }

    func remap(page old: PDFPage, to replacement: PDFPage, annotations pairs: [(PDFAnnotation, PDFAnnotation)]) {
        let id = pageID(old)
        pageIDs.removeValue(forKey: ObjectIdentifier(old))
        let identity = Identity(replacement, id: id)
        pageIDs[ObjectIdentifier(replacement)] = identity
        pagesByID[id] = identity
        for (oldAnnotation, newAnnotation) in pairs {
            let id = annotationID(oldAnnotation)
            annotations.removeValue(forKey: ObjectIdentifier(oldAnnotation))
            bind(newAnnotation, to: id)
        }
    }

    func prepare(_ transaction: PDFTransaction, reverse: Bool, document: PDFDocument,
                 supplied: [UUID: PDFAnnotation] = [:]) throws -> Prepared {
        var result = Prepared()
        for rotation in transaction.rotations {
            let page = try page(rotation.page, document: document)
            let before = reverse ? rotation.after : rotation.before
            guard page.rotation == before else { throw TransactionFailure.invalidTransition }
            result.rotations.append(.init(page: page, before: before, after: reverse ? rotation.before : rotation.after))
        }
        for comment in transaction.comments {
            let page = try page(comment.page, document: document)
            let before = reverse ? comment.after : comment.before
            guard let annotation = page.annotations.first(where: { knownID($0) == comment.annotation }),
                  comment.field.value(in: annotation) == before else { throw TransactionFailure.invalidTransition }
            result.comments.append(.init(annotation: annotation, field: comment.field, before: before, after: reverse ? comment.before : comment.after))
        }
        for change in transaction.pages {
            let page = try page(change.page, document: document)
            let current = page.annotations
            let ids = current.map(knownID)
            var next = current
            let affected = Set(change.annotations.map(\.id))
            var insertions: [(Int, PDFAnnotation)] = []
            var beforeStates: [(PDFAnnotation, AnnotationSnapshot)] = []
            var afterStates: [(PDFAnnotation, AnnotationSnapshot)] = []
            for delta in change.annotations {
                let from = reverse ? delta.after : delta.before
                let to = reverse ? delta.before : delta.after
                let position = ids.firstIndex(of: delta.id)
                guard position == from?.index else { throw TransactionFailure.invalidTransition }
                if let snapshot = from?.snapshot, let position {
                    guard snapshot.matches(current[position]) else { throw TransactionFailure.invalidTransition }
                    beforeStates.append((current[position], snapshot))
                }
                if let to {
                    let annotation: PDFAnnotation
                    if let supplied = supplied[delta.id] { annotation = supplied }
                    else if let snapshot = to.snapshot { annotation = try snapshot.make() }
                    else if let position { annotation = current[position] }
                    else { throw TransactionFailure.invalidTransition }
                    if let snapshot = to.snapshot {
                        guard snapshot.matches(annotation) else { throw TransactionFailure.invalidResource }
                        afterStates.append((annotation, snapshot))
                    }
                    bind(annotation, to: delta.id)
                    insertions.append((to.index, annotation))
                }
            }
            next.removeAll { annotation in knownID(annotation).map { affected.contains($0) } ?? false }
            for (index, annotation) in insertions.sorted(by: { $0.0 < $1.0 }) {
                guard (0...next.count).contains(index) else { throw TransactionFailure.invalidTransition }
                next.insert(annotation, at: index)
            }
            result.pages.append(.init(page: page, before: current, after: next, beforeStates: beforeStates, afterStates: afterStates))
        }
        return result
    }
}
