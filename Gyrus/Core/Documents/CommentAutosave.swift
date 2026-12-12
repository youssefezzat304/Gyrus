import Foundation
import PDFKit
import CryptoKit

nonisolated struct SavedComment: Codable, Sendable {
    let id: String
    let page: Int
    let host: String?
    let annotationPDF: Data?
    var text: String
    var nativeID: String?
    var pointBounds: CGRect?
}
nonisolated struct CommentDraft: Codable, Sendable {
    var text: String
    var regions: [CommentDraftRegion]
    var host: String?
    var isTextSelection: Bool
    var noteID: String?
}
nonisolated struct CommentDraftRegion: Codable, Sendable {
    let page: Int
    let bounds: CGRect
}
nonisolated struct CommentState: Codable, Sendable {
    var file: RecentDocument?
    var comments: [SavedComment]
    var draft: CommentDraft?
    var sourceFingerprint: String?
    var needsEmbedding: Bool?
    var removed: [RemovedComment]?
    var pendingArchives: [ArchivedComments]?
}
nonisolated struct RemovedComment: Codable, Sendable {
    let page: Int
    let id: String
    let nativeID: String?
}

/// Separate instances of PDFDocument are confined to the writer queue.
nonisolated enum CommentIO {
    static let identity = PDFAnnotationKey(rawValue: "/GyrusCommentIdentity")
    static let comment = PDFAnnotationKey(rawValue: "/GyrusComment")
    static let host = PDFAnnotationKey(rawValue: "/GyrusCommentHost")
    static func apply(_ state: CommentState, to document: PDFDocument, pages: Set<Int>? = nil) {
        for item in state.removed ?? [] where pages?.contains(item.page) ?? true {
            guard item.page >= 0, item.page < document.pageCount, let page = document.page(at: item.page) else { continue }
            for annotation in page.annotations where matches(annotation, id: item.id, nativeID: item.nativeID) {
                if PDFDrawing.id(of: annotation) != nil { annotation.removeValue(forAnnotationKey: comment) }
                else { page.removeAnnotation(annotation) }
            }
        }
        for item in state.comments where pages?.contains(item.page) ?? true {
            guard item.page >= 0, item.page < document.pageCount, let page = document.page(at: item.page) else { continue }
            let annotations = page.annotations
            let existing = annotations.first { matches($0, id: item.id, nativeID: item.nativeID) }
            if let target = item.host, let drawing = annotations.first(where: { annotation in
                if annotation.value(forAnnotationKey: host) as? String == target || annotation.value(forAnnotationKey: .name) as? String == target { return true }
                return PDFDrawing.id(of: annotation).map { "gyrus-drawing-v1/" + $0.uuidString } == target
            }) {
                if let existing, existing !== drawing { page.removeAnnotation(existing) }
                drawing.setValue(item.text, forAnnotationKey: comment)
                drawing.setValue(item.id, forAnnotationKey: identity)
                drawing.setValue(target, forAnnotationKey: host)
            } else if let existing {
                PDFMarkup.setCommentText(item.text, on: existing)
                existing.setValue(item.id, forAnnotationKey: identity)
            } else if item.nativeID == nil, let annotation = makeAnnotation(item) {
                annotation.setValue(item.id, forAnnotationKey: identity)
                if annotation.type == "Text" { annotation.contents = item.text }
                else { annotation.setValue(item.text, forAnnotationKey: comment) }
                page.addAnnotation(annotation)
            }
        }
    }

    private static func matches(_ annotation: PDFAnnotation, id: String, nativeID: String?) -> Bool {
        if annotation.value(forAnnotationKey: identity) as? String == id { return true }
        return nativeID.map { HistoryCodec.identity(annotation) == $0 } ?? false
    }

    private static func makeAnnotation(_ item: SavedComment) -> PDFAnnotation? {
        if let bounds = item.pointBounds {
            let annotation = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
            annotation.color = .systemYellow
            annotation.setValue("gyrus-comment/" + item.id, forAnnotationKey: .name)
            return annotation
        }
        guard let bytes = item.annotationPDF, let document = PDFDocument(data: bytes),
              let annotation = document.page(at: 0)?.annotations.first else { return nil }
        return annotation.copy() as? PDFAnnotation
    }
}

/// Retains one pending snapshot while a sidecar write is in flight.
nonisolated final class CommentAutosave: @unchecked Sendable {
    struct Request: Sendable {
        let revision: Int
        let state: CommentState
        let baseline: Data
        let image: ImageDocumentIO.Payload?
        let completion: @MainActor @Sendable (Int, String?) -> Void
    }

    let url: URL
    private let queue = DispatchQueue(label: "Gyrus.comment-sidecars", qos: .utility, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var latest: Request?
    private var scheduled = false
    private var durableRevision = 0
    private var writeError: String?
    private var archiveError: String?
    private var archives: [ArchivedComments] = []

    init(root: URL, file: URL, sourceKey: String? = nil) {
        let key = SHA256.hash(data: Data(file.standardizedFileURL.resolvingSymlinksInPath().path.utf8))
            .map { String(format: "%02x", $0) }.joined()
        url = root.appendingPathComponent("Comments/" + key + (sourceKey.map { "-" + $0 } ?? "") + ".json")
    }

    private init(url: URL) { self.url = url }

    func binding(root: URL, file: URL, fingerprint: String, data: Data) -> (CommentAutosave, CommentState?, String?) {
        var warning: String?
        do {
            if let state = try load() {
                if state.sourceFingerprint == fingerprint || (state.sourceFingerprint == nil && recognizes(data)) {
                    return (self, state, nil)
                }
                warning = "Saved comments belong to an older version of this PDF. The local copy was preserved."
            } else { return (self, nil, nil) }
        } catch { warning = "Comments could not be loaded: " + error.localizedDescription }
        let prefix = url.deletingPathExtension().lastPathComponent + "-"
        let files = (try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        for candidate in files where candidate.lastPathComponent.hasPrefix(prefix) && candidate.pathExtension == "json" {
            let writer = CommentAutosave(url: candidate)
            if let state = try? writer.load(), state.sourceFingerprint == fingerprint { return (writer, state, nil) }
        }
        return (CommentAutosave(root: root, file: file, sourceKey: fingerprint), nil, warning)
    }

    @discardableResult
    func archive(_ state: CommentState) -> Bool {
        var archived = state
        archived.pendingArchives = nil
        let accepted = lock.withLock {
            guard archives.count < 64 else { return false }
            archives.append(ArchivedComments(id: UUID(), state: archived,
                source: url.appendingPathExtension("source.pdf"), discardedAt: Date()))
            return true
        }
        if accepted { schedule() }
        return accepted
    }

    func restoreArchives(_ archived: [ArchivedComments]?) {
        guard let archived, !archived.isEmpty else { return }
        lock.withLock { archives = Array(archived.prefix(64)) }
        schedule()
    }

    func recognizes(_ data: Data) -> Bool {
        let digest = ImageDocumentIO.digest(data)
        return ["digest", "origin"].contains { suffix in
            (try? String(contentsOf: url.appendingPathExtension(suffix), encoding: .utf8)) == digest
        }
    }

    func load() throws -> CommentState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(CommentState.self, from: Data(contentsOf: url))
    }

    func enqueue(_ request: Request) {
        lock.withLock { latest = request }
        schedule()
    }

    private func schedule() {
        let shouldStart = lock.withLock {
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if shouldStart { queue.async { self.runPending() } }
    }

    private func runPending() {
        let batch = lock.withLock {
            let request = latest
            latest = nil
            return (request, archives)
        }
        do {
            if !batch.1.isEmpty {
                let folder = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CommentTrash")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for item in batch.1 {
                    try JSONEncoder().encode(item).write(to: folder.appendingPathComponent(item.id.uuidString + ".json"), options: .atomic)
                    lock.withLock { archives.removeAll { $0.id == item.id } }
                }
            }
            archiveError = nil
        } catch { archiveError = error.localizedDescription }
        if let request = batch.0 {
            do {
                try write(request)
                durableRevision = request.revision
                writeError = nil
            } catch { writeError = error.localizedDescription }
            let error = writeError ?? archiveError
            DispatchQueue.main.async { request.completion(request.revision, error) }
        }
        let again = lock.withLock {
            scheduled = false
            return latest != nil || archives.contains { item in !batch.1.contains { $0.id == item.id } }
        }
        if again { schedule() }
    }

    private func write(_ request: Request) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let source = url.appendingPathExtension("source.pdf")
        if !FileManager.default.fileExists(atPath: source.path) { try request.baseline.write(to: source, options: .atomic) }
        if let image = request.image {
            let original = url.appendingPathExtension("source.image")
            if !FileManager.default.fileExists(atPath: original.path) { try image.source.write(to: original, options: .atomic) }
            let metadata = original.appendingPathExtension("json")
            if !FileManager.default.fileExists(atPath: metadata.path) {
                try JSONEncoder().encode(image.metadata).write(to: metadata, options: .atomic)
            }
        }
        var state = request.state
        let pending = lock.withLock { archives }
        state.pendingArchives = pending.isEmpty ? nil : pending
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    func flushAsync(through revision: Int) async throws -> (revision: Int, error: String?) {
        let waiter = FlushWaiter()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.attach(continuation)
                queue.async {
                    if self.durableRevision < revision || self.archiveError != nil { self.runPending() }
                    let error = self.durableRevision < revision ? self.writeError ?? "The comment revision is still pending." : self.archiveError
                    waiter.finish(.success((self.durableRevision, error)))
                }
            }
        } onCancel: { waiter.finish(.failure(CancellationError())) }
    }

    private final class FlushWaiter: @unchecked Sendable {
        typealias Value = (revision: Int, error: String?)
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?
        private var result: Result<Value, Error>?

        func attach(_ continuation: CheckedContinuation<Value, Error>) {
            lock.withLock {
                if let result { continuation.resume(with: result) }
                else { self.continuation = continuation }
            }
        }

        func finish(_ result: Result<Value, Error>) {
            lock.withLock {
                guard self.result == nil else { return }
                self.result = result
                continuation?.resume(with: result)
                continuation = nil
            }
        }
    }
}

nonisolated struct ArchivedComments: Codable, Identifiable, Sendable {
    let id: UUID
    let state: CommentState
    let source: URL
    let discardedAt: Date
}
nonisolated enum CommentRecovery {
    struct Discovery {
        var drafts: [(URL, CommentState)] = []
        var trash: [ArchivedComments] = []
        var issues: [String] = []
    }

    static func discover(root: URL) -> Discovery {
        let drafts = read(CommentState.self, in: root.appendingPathComponent("Comments"))
        let trash = read(ArchivedComments.self, in: root.appendingPathComponent("CommentTrash"))
        return Discovery(drafts: drafts.0.filter { $0.1.draft != nil }, trash: trash.0.map(\.1), issues: drafts.1 + trash.1)
    }

    static func drafts(root: URL) -> [(URL, CommentState)] {
        read(CommentState.self, in: root.appendingPathComponent("Comments")).0.filter { $0.1.draft != nil }
    }

    static func trash(root: URL) -> [ArchivedComments] {
        read(ArchivedComments.self, in: root.appendingPathComponent("CommentTrash")).0.map(\.1)
    }

    private static func read<Value: Decodable>(_ type: Value.Type, in folder: URL) -> ([(URL, Value)], [String]) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return ([], []) }
        var items: [(URL, Value)] = [], issues: [String] = []
        do {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            for url in files where url.pathExtension == "json" {
                do { items.append((url, try JSONDecoder().decode(type, from: Data(contentsOf: url)))) }
                catch { issues.append("A comment record could not be read: " + error.localizedDescription) }
            }
        } catch { issues.append("Comment recovery could not be read: " + error.localizedDescription) }
        return (items, issues)
    }
    static func delete(_ item: ArchivedComments, root: URL) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("CommentTrash/" + item.id.uuidString + ".json"))
    }
    static func clearDraft(at url: URL, state: CommentState) throws {
        var copy = state
        copy.draft = nil
        try JSONEncoder().encode(copy).write(to: url, options: .atomic)
    }
}
