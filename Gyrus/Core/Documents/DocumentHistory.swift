import Foundation
import SQLite3

nonisolated struct HistoryDelta: Codable, Sendable {
    let prefix: Int
    let removed: Data
    let inserted: Data
    init(before: Data, after: Data) {
        let a = [UInt8](before), b = [UInt8](after)
        var p = 0
        while p < min(a.count, b.count), a[p] == b[p] { p += 1 }
        var s = 0
        while s < min(a.count, b.count) - p, a[a.count - s - 1] == b[b.count - s - 1] { s += 1 }
        prefix = p
        removed = Data(a[p..<(a.count - s)])
        inserted = Data(b[p..<(b.count - s)])
    }
    func apply(to data: Data, reverse: Bool = false) throws -> Data {
        let old = reverse ? inserted : removed, new = reverse ? removed : inserted
        guard prefix >= 0, prefix <= data.count, old.count <= data.count - prefix,
              data.subdata(in: prefix..<(prefix + old.count)) == old else { throw HistoryFailure.invalid }
        var result = data
        result.replaceSubrange(prefix..<(prefix + old.count), with: new)
        return result
    }
}
nonisolated struct HistoryAction: Codable, Identifiable, Sendable {
    var id = UUID()
    let title: String
    let page: Int
    let date: Date
    var delta: HistoryDelta? = nil
    var operation: HistoryOperation? = nil
    var beforeState: String? = nil
    var sequence: Int? = nil
    var resultDigest: String?
    var displayTitle: String {
        switch title {
        case "Rotate page": "Rotation"
        case "Edit comment": "Comment"
        case "Change markup", "Change markup or comment", "Edit drawing": "Annotation"
        default: title
        }
    }
}
nonisolated struct DocumentHistory: Codable, Sendable {
    var lastSequence: Int?
    var checkpointData: Data?
    var checkpointState: String?
    var baselineID: UUID?
    var sourceBaseline: Data?
    var retired: [HistoryAction]?
    var baseline: Data
    var entries: [HistoryAction] = []
    var cursor = 0
    var savedDigest: String
    var baselineDigest: String?
    var currentDigest: String? { cursor == 0 ? baselineDigest : entries.indices.contains(cursor - 1) ? entries[cursor - 1].resultDigest : nil }
    var current: Data {
        get throws {
            if entries.contains(where: { $0.operation != nil }) || !(retired ?? []).isEmpty { return try HistoryCodec.materialize(self) }
            return try entries.prefix(cursor).reduce(baseline) { data, entry in
                guard let delta = entry.delta else { throw HistoryFailure.invalid }; return try delta.apply(to: data)
            }
        }
    }
    var savedPosition: Int? {
        if (baselineDigest ?? ImageDocumentIO.digest(baseline)) == savedDigest { return 0 }
        return entries.firstIndex { $0.resultDigest == savedDigest }.map { $0 + 1 }
    }
    mutating func record(_ data: Data, title: String, page: Int, date: Date = Date(), limit: Int) throws {
        if baselineDigest == nil { baselineDigest = ImageDocumentIO.digest(baseline) }
        let before = try current
        guard before != data else { return }
        entries = Array(entries.prefix(cursor))
        entries.append(HistoryAction(title: title, page: page, date: date, delta: HistoryDelta(before: before, after: data), resultDigest: ImageDocumentIO.digest(data)))
        cursor += 1
        try trim(limit)
    }
    mutating func trim(_ limit: Int) throws {
        let capacity = min(512, max(64, limit))
        let drop = max(0, cursor - capacity)
        if entries.contains(where: { $0.operation != nil }) {
            retired = (retired ?? []) + Array(entries.prefix(drop))
            if drop > 0 { baselineDigest = entries[drop - 1].resultDigest }
        } else {
            for entry in entries.prefix(drop) { guard let delta = entry.delta else { throw HistoryFailure.invalid }; baseline = try delta.apply(to: baseline) }
            if drop > 0 { baselineDigest = ImageDocumentIO.digest(baseline) }
        }
        entries.removeFirst(drop)
        cursor -= drop
        entries = Array(entries.prefix(capacity))
    }
}
nonisolated struct RecoveryCommentRegion: Codable, Sendable {
    let page: Int
    let bounds: CGRect
}
nonisolated struct RecoveryRecord: Codable, Identifiable, Sendable {
    var journalRevision: Int?
    var version = 1
    var id = UUID()
    var file: RecentDocument
    var history: DocumentHistory
    var readingState: PDFReadingState
    var sourceDigest: String?
    var fileCommitRevision: Int?
    var imageSource: Data?
    var imageMetadata: ImageDocumentIO.Metadata?
    var commentStorageURL: URL?
    var independentComments: CommentState?
    var commentDraftHost: String?
    var commentDraft: String = ""
    var commentRegions: [RecoveryCommentRegion]?
    var pendingSaveURL: URL?
    var pendingSaveDigest: String?
    var draftDrawing: PDFDrawing?
    var draftDrawingPage: Int?
    var draftDrawingIsNew: Bool?
    var commentPage: Int?
    var commentBounds: CGRect?
    var commentAnnotationIndex: Int?
    var discardedAt: Date?
    var standaloneSnapshotURL: URL?
    var updatedAt = Date()
    var needsRecovery = true
}
nonisolated enum HistoryFailure: LocalizedError {
    case invalid, storage(String)
    var errorDescription: String? {
        switch self {
        case .invalid: "The recovery history could not be read. Its existing files have been preserved."
        case .storage(let reason): reason
        }
    }
}

/// Discovery, trash retention, and legacy v1 compatibility. New writes use HistoryJournal.
nonisolated final class RecoveryStore: Sendable {
    static let shared = RecoveryStore()
    let root: URL
    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.youssef.superpdf/Recovery", isDirectory: true)) { self.root = root }
    private func database<T>(_ id: UUID, _ body: (OpaquePointer) throws -> T) throws -> T {
        let trash = root.appendingPathComponent("Trash/" + id.uuidString, isDirectory: true)
        let folder = FileManager.default.fileExists(atPath: trash.path) ? trash : root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var db: OpaquePointer?
        guard sqlite3_open(folder.appendingPathComponent("session.sqlite").path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }; throw HistoryFailure.storage("Cannot open recovery database")
        }
        defer { sqlite3_close(db) }
        func sql(_ text: String) throws {
            guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db))) }
        }
        try sql("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS recovery (id INTEGER PRIMARY KEY, payload BLOB NOT NULL);")
        return try body(db)
    }
    func save(_ record: RecoveryRecord, discardPrevious: Bool = false) throws {
        let data = try JSONEncoder().encode(record)
        try database(record.id) { db in
            let previous = discardPrevious ? "DELETE FROM recovery WHERE id=2;" : "INSERT OR REPLACE INTO recovery(id,payload) SELECT 2,payload FROM recovery WHERE id=1;"
            guard sqlite3_exec(db, "BEGIN IMMEDIATE; " + previous, nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
            var committed = false
            defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO recovery(id,payload) VALUES(1,?)", -1, &statement, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
            defer { sqlite3_finalize(statement) }
            let result = data.withUnsafeBytes { bytes -> Int32 in
                sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                return sqlite3_step(statement)
            }
            guard result == SQLITE_DONE else { throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db))) }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
            committed = true
            if discardPrevious {
                sqlite3_finalize(statement)
                statement = nil
                guard sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
            }
        }
        if record.discardedAt != nil {
            let source = root.appendingPathComponent(record.id.uuidString)
            if FileManager.default.fileExists(atPath: source.path) {
                let trash = root.appendingPathComponent("Trash", isDirectory: true)
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: source, to: trash.appendingPathComponent(record.id.uuidString))
            }
        }
    }
    func record(_ id: UUID, metadataOnly: Bool = false) throws -> RecoveryRecord? {
        let active = root.appendingPathComponent(id.uuidString)
        let folder = FileManager.default.fileExists(atPath: active.path) ? active : root.appendingPathComponent("Trash/" + id.uuidString)
        do {
            if var record = try JournalDatabase.readJournal(folder, version: 3, metadataOnly: metadataOnly)
                ?? JournalDatabase.readJournal(folder, version: 2, metadataOnly: metadataOnly)
                ?? JournalDatabase.readLegacy(folder, metadataOnly: metadataOnly) {
                if folder != active {
                    let data = try? Data(contentsOf: folder.appendingPathComponent("discarded.json"))
                    record.discardedAt = data.flatMap { try? JSONDecoder().decode(Date.self, from: $0) } ?? record.discardedAt
                }
                return record
            }
        } catch {
            if folder == active, let snapshot = try RecoverySnapshot.record(in: folder, metadataOnly: metadataOnly) { return snapshot }
            throw error
        }
        return folder == active ? try RecoverySnapshot.record(in: folder, metadataOnly: metadataOnly) : nil
    }

    struct Discovery {
        var records: [RecoveryRecord] = []
        var issues: [String] = []
    }

    func records(metadataOnly: Bool = false) throws -> [RecoveryRecord] {
        try discover(metadataOnly: metadataOnly).records
    }

    func discover(metadataOnly: Bool = true) throws -> Discovery {
        guard FileManager.default.fileExists(atPath: root.path) else { return Discovery() }
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let trash = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Trash"), includingPropertiesForKeys: nil)) ?? []
        var results = Discovery()
        for id in Set((folders + trash).compactMap { UUID(uuidString: $0.lastPathComponent) }) {
            do {
                if let record = try record(id, metadataOnly: metadataOnly) {
                    results.records.append(record)
                    if record.standaloneSnapshotURL != nil { results.issues.append("Only a standalone PDF is available for \(record.file.filename).") }
                }
            } catch { results.issues.append("Recovery session \(id.uuidString): \(error.localizedDescription)") }
        }
        return results
    }
    func delete(_ id: UUID) throws {
        let active = root.appendingPathComponent(id.uuidString)
        let target = FileManager.default.fileExists(atPath: active.path) ? active : root.appendingPathComponent("Trash/" + id.uuidString)
        try FileManager.default.removeItem(at: target)
    }

    func moveToTrash(_ id: UUID, at date: Date = Date()) throws {
        let manager = FileManager.default
        let source = root.appendingPathComponent(id.uuidString)
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        let destination = trash.appendingPathComponent(id.uuidString)
        let artifacts = RecoveryArtifacts(folder: source)
        try artifacts.withAccess {
            if manager.fileExists(atPath: destination.path), !manager.fileExists(atPath: source.path) { return }
            try manager.createDirectory(at: trash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(date).write(to: source.appendingPathComponent("discarded.json"), options: .atomic)
            try manager.moveItem(at: source, to: destination)
        }
    }
    var diskUsage: Int64 {
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } }.reduce(Int64(0)) { $0 + Int64($1) }
    }
    func purge(now: Date = Date()) throws {
        for item in CommentRecovery.trash(root: root) where now.timeIntervalSince(item.discardedAt) >= 7 * 86400 {
            try CommentRecovery.delete(item, root: root)
        }
        for record in try records(metadataOnly: true) where record.discardedAt.map({ now.timeIntervalSince($0) >= 7 * 86400 }) == true { try delete(record.id) }
    }
}
