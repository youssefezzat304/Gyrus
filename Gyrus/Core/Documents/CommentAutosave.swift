import Foundation
import PDFKit
import CryptoKit

nonisolated struct SavedComment: Codable, Sendable {
    let id: String
    let page: Int
    let host: String?
    let annotationPDF: Data?
    var text: String
}
nonisolated struct CommentDraft: Codable, Sendable {
    var text: String
    var regions: [CommentDraftRegion]
    var host: String?
    var isTextSelection: Bool
}
nonisolated struct CommentDraftRegion: Codable, Sendable {
    let page: Int
    let bounds: CGRect
}
nonisolated struct CommentState: Codable, Sendable {
    var file: RecentDocument?
    var comments: [SavedComment]
    var draft: CommentDraft?
}

/// Separate instances of PDFDocument are confined to the writer queue.
nonisolated enum CommentIO {
    static let identity = PDFAnnotationKey(rawValue: "/GyrusCommentIdentity")
    static let comment = PDFAnnotationKey(rawValue: "/GyrusComment")
    static let host = PDFAnnotationKey(rawValue: "/GyrusCommentHost")
    static func apply(_ comments: [SavedComment], to document: PDFDocument) {
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                let name = annotation.value(forAnnotationKey: .name) as? String ?? ""
                if name.hasPrefix("gyrus-drawing-v1/") || annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/GyrusDrawing")) != nil || annotation.value(forAnnotationKey: host) != nil {
                    annotation.removeValue(forAnnotationKey: comment)
                } else if annotation.type == "Text" || annotation.value(forAnnotationKey: comment) != nil {
                    page.removeAnnotation(annotation)
                }
            }
        }
        for item in comments {
            guard let page = document.page(at: item.page) else { continue }
            if let target = item.host {
                if let annotation = page.annotations.first(where: {
                    if ($0.value(forAnnotationKey: host) as? String) == target || ($0.value(forAnnotationKey: .name) as? String) == target { return true }
                    if let metadata = $0.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/GyrusDrawing")) as? String,
                       let object = try? JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any],
                       let id = object["id"] as? String { return "gyrus-drawing-v1/" + id == target }
                    return false
                }) {
                    annotation.setValue(item.text, forAnnotationKey: comment)
                    annotation.setValue(item.id, forAnnotationKey: identity)
                    annotation.setValue(target, forAnnotationKey: host)
                } else if let data = item.annotationPDF,
                          let annotation = PDFDocument(data: data)?.page(at: 0)?.annotations.first?.copy() as? PDFAnnotation {
                    annotation.contents = item.text
                    annotation.setValue(item.id, forAnnotationKey: identity)
                    page.addAnnotation(annotation)
                }
            } else if let data = item.annotationPDF,
                      let annotation = PDFDocument(data: data)?.page(at: 0)?.annotations.first?.copy() as? PDFAnnotation {
                annotation.setValue(item.id, forAnnotationKey: identity)
                if annotation.type == "Text" { annotation.contents = item.text }
                else { annotation.setValue(item.text, forAnnotationKey: comment) }
                page.addAnnotation(annotation)
            }
        }
    }
}

/// Every change queues a small sidecar write immediately. PDF materialization uses
/// a second queue and coalesces pending revisions, without a typing debounce.
nonisolated final class CommentAutosave: @unchecked Sendable {
    struct Request: @unchecked Sendable {
        let revision: Int
        let state: CommentState
        let target: URL?
        let baseline: Data
        let image: ImageDocumentIO.Payload?
        let file: RecentDocument
        let completion: @MainActor (Int, Result<Data?, Error>) -> Void
    }
    let url: URL
    private let sidecarQueue = DispatchQueue(label: "Gyrus.comment-sidecars", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let pdfQueue = DispatchQueue(label: "Gyrus.comment-pdf", qos: .utility, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var latest: Request?
    private var running = false
    private var pendingArchives: [ArchivedComments] = []
    private var archiveFailure: String?
    private var sidecarFailure: String?
    private var pdfFailure: String?
    private var lastWritten: Data?
    private var lastTarget: URL?
    private var lastFile: RecentDocument?
    init(root: URL, file: URL) {
        let key = SHA256.hash(data: Data(file.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        url = root.appendingPathComponent("Comments/" + key + ".json")
    }
    func archive(_ state: CommentState) {
        sidecarQueue.async { [self] in
            pendingArchives.append(ArchivedComments(id: UUID(), state: state,
                source: url.appendingPathExtension("source.pdf"), discardedAt: Date()))
            do { try writeArchives() } catch { archiveFailure = error.localizedDescription }
        }
    }
    private func writeArchives() throws {
        guard !pendingArchives.isEmpty else { archiveFailure = nil; return }
        let folder = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CommentTrash")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        while let item = pendingArchives.first {
            try JSONEncoder().encode(item).write(to: folder.appendingPathComponent(item.id.uuidString + ".json"), options: .atomic)
            pendingArchives.removeFirst()
        }
        archiveFailure = nil
    }
    func recognizes(_ data: Data) -> Bool {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return ["digest", "origin"].contains { suffix in
            (try? String(contentsOf: url.appendingPathExtension(suffix), encoding: .utf8)) == digest
        }
    }
    func load() throws -> CommentState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(CommentState.self, from: Data(contentsOf: url))
    }
    func enqueue(_ request: Request, materialize: Bool) {
        sidecarQueue.async { [self] in
            do {
                // A failed Trash archive must succeed before a newer sidecar can erase the old comment.
                try writeArchives()
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let origin = url.appendingPathExtension("origin")
                if !FileManager.default.fileExists(atPath: origin.path) {
                    let digest = SHA256.hash(data: request.baseline).map { String(format: "%02x", $0) }.joined()
                    try Data(digest.utf8).write(to: origin, options: .atomic)
                }
                let source = url.appendingPathExtension("source.pdf")
                if !FileManager.default.fileExists(atPath: source.path) { try request.baseline.write(to: source, options: .atomic) }
                if let image = request.image {
                    let original = url.appendingPathExtension("source.image")
                    if !FileManager.default.fileExists(atPath: original.path) {
                        try image.source.write(to: original, options: .atomic)
                        try JSONEncoder().encode(image.metadata).write(to: original.appendingPathExtension("json"), options: .atomic)
                    }
                }
                try JSONEncoder().encode(request.state).write(to: url, options: .atomic)
                sidecarFailure = nil
                if materialize {
                    lock.lock()
                    latest = request
                    let start = !running
                    running = true
                    lock.unlock()
                    if start { pdfQueue.async { self.drain() } }
                } else {
                    DispatchQueue.main.async { request.completion(request.revision, .success(nil)) }
                }
            } catch {
                sidecarFailure = error.localizedDescription
                DispatchQueue.main.async { request.completion(request.revision, .failure(error)) }
            }
        }
    }
    private func drain() {
        while true {
            lock.lock()
            guard let request = latest else { running = false; lock.unlock(); return }
            latest = nil
            lock.unlock()
            autoreleasepool {
                do {
                    var output: Data?
                    if let target = request.target {
                        output = try SourceWriteCoordinator.withAccess(target) {
                        let resolved = try request.file.resolveURL()
                        let access = resolved.startAccessingSecurityScopedResource()
                        defer { if access { resolved.stopAccessingSecurityScopedResource() } }
                        let actual = try Data(contentsOf: target)
                        guard SourceWriteCoordinator.accepts(actual, expected: request.baseline, at: target) else { throw CocoaError(.fileWriteFileExists) }
                        guard let document = PDFDocument(data: actual) else { throw CocoaError(.fileReadCorruptFile) }
                        CommentIO.apply(request.state.comments, to: document)
                        guard let data = document.dataRepresentation() else { throw CocoaError(.fileWriteUnknown) }
                        try data.write(to: target, options: .atomic)
                        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                        try Data(digest.utf8).write(to: url.appendingPathExtension("digest"), options: .atomic)
                        lastWritten = data
                        lastTarget = target
                        lastFile = request.file
                        SourceWriteCoordinator.didWrite(data, to: target, digest: digest)
                        return data
                        }
                    }
                    pdfFailure = nil
                    DispatchQueue.main.async { request.completion(request.revision, .success(output)) }
                } catch {
                    pdfFailure = error.localizedDescription
                    DispatchQueue.main.async { request.completion(request.revision, .failure(error)) }
                }
            }
        }
    }
    func flushAsync() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: self.flush()) }
        }
    }
    func latestWrite() async -> (Data, URL)? {
        await withCheckedContinuation { continuation in
            pdfQueue.async {
                let resolved = try? self.lastFile?.resolveURL()
                let access = resolved?.startAccessingSecurityScopedResource() ?? false
                defer { if access { resolved?.stopAccessingSecurityScopedResource() } }
                continuation.resume(returning: self.lastTarget.flatMap { target in
                    (SourceWriteCoordinator.latest(at: target) ?? self.lastWritten).map { ($0, target) }
                })
            }
        }
    }
    func flush() -> String? {
        let sidecar = sidecarQueue.sync { archiveFailure ?? sidecarFailure }
        let pdf = pdfQueue.sync { pdfFailure }
        return sidecar ?? pdf
    }
}

nonisolated struct ArchivedComments: Codable, Identifiable, Sendable {
    let id: UUID
    let state: CommentState
    let source: URL
    let discardedAt: Date
}
nonisolated enum CommentRecovery {
    static func drafts(root: URL) throws -> [(URL, CommentState)] {
        let folder = root.appendingPathComponent("Comments")
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.compactMap { url in
                let state = try JSONDecoder().decode(CommentState.self, from: Data(contentsOf: url))
                return state.draft == nil ? nil : (url, state)
            }
    }
    static func trash(root: URL) throws -> [ArchivedComments] {
        let folder = root.appendingPathComponent("CommentTrash")
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.map { try JSONDecoder().decode(ArchivedComments.self, from: Data(contentsOf: $0)) }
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
