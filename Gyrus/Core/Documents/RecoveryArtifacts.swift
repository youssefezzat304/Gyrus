import Foundation
import PDFKit

nonisolated struct RecoveryArtifacts: Sendable {
    let folder: URL

    private static let registry = NSLock()
    nonisolated(unsafe) private static var sessions: [String: (lock: NSLock, users: Int)] = [:]

    func withAccess<T>(_ body: () throws -> T) rethrows -> T {
        let key = folder.standardizedFileURL.path
        let lock = Self.registry.withLock {
            let entry = Self.sessions[key] ?? (lock: NSLock(), users: 0)
            Self.sessions[key] = (entry.lock, entry.users + 1)
            return entry.lock
        }
        defer {
            Self.registry.withLock {
                if Self.sessions[key]?.users == 1 { Self.sessions.removeValue(forKey: key) }
                else { Self.sessions[key]?.users -= 1 }
            }
        }
        return try lock.withLock(body)
    }

    struct Reference: Codable, Sendable {
        let fingerprint: String
        let byteCount: Int
    }

    func publish(_ bytes: Data, fingerprint: String? = nil) throws -> Data {
        let reference = Reference(fingerprint: fingerprint ?? ImageDocumentIO.digest(bytes), byteCount: bytes.count)
        let destination = try location(reference)
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !manager.fileExists(atPath: destination.path) {
            let root = folder.deletingLastPathComponent().lastPathComponent == "Trash"
                ? folder.deletingLastPathComponent().deletingLastPathComponent() : folder.deletingLastPathComponent()
            if bytes.count >= 1_048_576, RecoveryStore(root: root).diskUsage + Int64(bytes.count) > 5 * 1024 * 1024 * 1024 {
                throw HistoryFailure.storage("Recovery storage is full. Save an independent copy or free space in Recovery & History.")
            }
            try bytes.write(to: destination, options: .atomic)
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            try file.synchronize()
        } else {
            let size = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard size == reference.byteCount else { throw HistoryFailure.invalid }
        }
        return try JSONEncoder().encode(reference)
    }

    func read(_ encoded: Data) throws -> Data {
        let reference = try JSONDecoder().decode(Reference.self, from: encoded)
        let data = try Data(contentsOf: location(reference), options: .mappedIfSafe)
        guard data.count == reference.byteCount, ImageDocumentIO.digest(data) == reference.fingerprint else {
            throw HistoryFailure.storage("A required recovery artifact is damaged.")
        }
        return data
    }

    func prune(keeping references: [Data]) throws {
        let retained = try Set(references.map { try JSONDecoder().decode(Reference.self, from: $0).fingerprint })
        let directory = folder.appendingPathComponent("Artifacts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where !retained.contains(file.lastPathComponent) && file.lastPathComponent.utf8.count == 64 {
            try FileManager.default.removeItem(at: file)
        }
    }

    private func location(_ reference: Reference) throws -> URL {
        let digest = reference.fingerprint
        guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw HistoryFailure.invalid
        }
        return folder.appendingPathComponent("Artifacts", isDirectory: true).appendingPathComponent(digest)
    }
}

nonisolated struct RecoverySnapshot: Codable, Sendable {
    var version = 1
    let session: UUID
    let generation: UUID
    let state: String
    let revision: Int
    let commentRevision: Int
    let file: RecentDocument
    let readingState: PDFReadingState
    let created: Date
    let fingerprint: String
    let byteCount: Int

    static func publish(_ record: RecoveryRecord, comments: CommentState, commentRevision: Int, generation: UUID, root: URL) throws {
        let span = HistoryInstrumentation.begin("StandaloneRecovery")
        defer { HistoryInstrumentation.end("StandaloneRecovery", span) }
        let document = try HistoryCodec.render(record.history)
        CommentIO.apply(comments, to: document)
        let pdf = try HistoryCodec.encode(document)
        guard let output = PDFDocument(data: pdf), output.pageCount > 0, output.pageCount == document.pageCount else {
            throw HistoryFailure.invalid
        }
        guard RecoveryStore(root: root).diskUsage + Int64(pdf.count) <= 5 * 1024 * 1024 * 1024 else { return }
        let snapshots = root.appendingPathComponent(record.id.uuidString).appendingPathComponent("Snapshots")
        let manager = FileManager.default
        try manager.createDirectory(at: snapshots, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = UUID().uuidString
        let staged = snapshots.appendingPathComponent(".pending-" + name)
        let target = snapshots.appendingPathComponent(name)
        try manager.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staged) }
        let manifest = RecoverySnapshot(session: record.id, generation: generation,
            state: record.history.currentDigest ?? record.history.savedDigest, revision: record.journalRevision ?? 0,
            commentRevision: commentRevision, file: record.file, readingState: record.readingState,
            created: Date(), fingerprint: ImageDocumentIO.digest(pdf), byteCount: pdf.count)
        let path = staged.appendingPathComponent("document.pdf")
        try pdf.write(to: path)
        let file = try FileHandle(forWritingTo: path)
        defer { try? file.close() }
        try file.synchronize()
        try JSONEncoder().encode(manifest).write(to: staged.appendingPathComponent("manifest.json"))
        try manager.moveItem(at: staged, to: target)
        for (_, obsolete) in candidates(in: snapshots).dropFirst(2) { try? manager.removeItem(at: obsolete) }
    }

    static func record(in folder: URL, metadataOnly: Bool) throws -> RecoveryRecord? {
        let snapshots = folder.appendingPathComponent("Snapshots")
        for (manifest, url) in candidates(in: snapshots) {
            let path = url.appendingPathComponent("document.pdf")
            guard let size = try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == manifest.byteCount else { continue }
            let data: Data
            if metadataOnly { data = Data() }
            else {
                guard let pdf = try? Data(contentsOf: path, options: .mappedIfSafe), ImageDocumentIO.digest(pdf) == manifest.fingerprint else { continue }
                data = pdf
            }
            return RecoveryRecord(journalRevision: manifest.revision, version: 3, id: manifest.session,
                file: manifest.file, history: DocumentHistory(baseline: data, savedDigest: "recovery-copy", baselineDigest: manifest.state),
                readingState: manifest.readingState, standaloneSnapshotURL: path, updatedAt: manifest.created)
        }
        return nil
    }

    static func compatiblePDF(root: URL, request: SaveRequest) -> (Data, String)? {
        let snapshots = root.appendingPathComponent(request.session.uuidString).appendingPathComponent("Snapshots")
        for (manifest, url) in candidates(in: snapshots) where manifest.generation == request.generation &&
            manifest.state == request.state.rawValue && manifest.commentRevision == request.commentRevision {
            let path = url.appendingPathComponent("document.pdf")
            if let data = try? Data(contentsOf: path, options: .mappedIfSafe), data.count == manifest.byteCount,
               ImageDocumentIO.digest(data) == manifest.fingerprint { return (data, manifest.fingerprint) }
        }
        return nil
    }

    private static func candidates(in snapshots: URL) -> [(RecoverySnapshot, URL)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> (RecoverySnapshot, URL)? in
            guard UUID(uuidString: url.lastPathComponent) != nil,
                  let bytes = try? Data(contentsOf: url.appendingPathComponent("manifest.json")),
                  let manifest = try? JSONDecoder().decode(RecoverySnapshot.self, from: bytes), manifest.version == 1 else { return nil }
            return (manifest, url)
        }.sorted { $0.0.created > $1.0.created }
    }
}
