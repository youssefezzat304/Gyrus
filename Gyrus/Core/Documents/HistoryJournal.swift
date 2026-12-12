import Foundation
import PDFKit
import SQLite3

/// The connection and all PDF materialization are isolated from the UI executor.
nonisolated final class JournalDatabase: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Gyrus.history-journal", qos: .utility, autoreleaseFrequency: .workItem)
    private var connections: [UUID: OpaquePointer] = [:]
    private let fault: (@Sendable (String) throws -> Void)?
    private var knownEntries: [UUID: Set<UUID>] = [:]
    private var knownAssets: [UUID: Set<String>] = [:]
    private var initialized: Set<UUID> = []
    private var baselineIDs: [UUID: UUID] = [:]
    private var revisions: [UUID: Int] = [:]
    private var checkpoints: [UUID: String] = [:]
    let root: URL
    init(root: URL, fault: (@Sendable (String) throws -> Void)? = nil) { self.root = root; self.fault = fault }
    func run<T: Sendable>(_ body: @escaping @Sendable (JournalDatabase) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { autoreleasepool { continuation.resume(with: Result { try body(self) }) } }
        }
    }
    func boundary(_ name: String) throws { try fault?(name) }
    private func sql(_ db: OpaquePointer, _ text: String) throws {
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db))) }
    }
    private func connection(_ id: UUID) throws -> OpaquePointer {
        if let db = connections[id] { return db }
        let trash = root.appendingPathComponent("Trash/" + id.uuidString)
        let folder = FileManager.default.fileExists(atPath: trash.path) ? trash : root.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open(folder.appendingPathComponent("session.sqlite").path, &handle) == SQLITE_OK, let db = handle else { throw HistoryFailure.invalid }
        do {
            try sql(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS journal_meta(id INTEGER PRIMARY KEY,payload BLOB NOT NULL); CREATE TABLE IF NOT EXISTS journal_assets(id TEXT PRIMARY KEY,payload BLOB NOT NULL); CREATE TABLE IF NOT EXISTS journal_entries(id TEXT PRIMARY KEY,ordinal INTEGER NOT NULL,payload BLOB NOT NULL);")
            connections[id] = db
            return db
        } catch { sqlite3_close(db); throw error }
    }
    private func put(_ db: OpaquePointer, _ sql: String, data: Data, key: String? = nil, ordinal: Int? = nil) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var index: Int32 = 1
        if let key { sqlite3_bind_text(statement, index, key, -1, transient); index += 1 }
        if let ordinal { sqlite3_bind_int64(statement, index, Int64(ordinal)); index += 1 }
        let status = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob64(statement, index, bytes.baseAddress, UInt64(bytes.count), transient)
            return sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db))) }
    }
    private func archive(_ snapshot: AnnotationSnapshot?, db: OpaquePointer, referenced: inout Set<String>, available: inout Set<String>) throws -> AnnotationSnapshot? {
        guard let snapshot else { return nil }
        switch snapshot {
        case .drawing(var drawing):
            guard let png = drawing.signaturePNG else { return snapshot }
            let key = "asset-" + ImageDocumentIO.digest(png)
            referenced.insert(key)
            if !available.contains(key) {
                try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: png, key: key)
                available.insert(key)
            }
            drawing.signaturePNG = nil
            return .drawingResource(drawing, key)
        case .native(let bytes):
            let key = "asset-" + ImageDocumentIO.digest(bytes)
            referenced.insert(key)
            if !available.contains(key) {
                try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: bytes, key: key)
                available.insert(key)
            }
            return .nativeResource(key)
        case .drawingResource(_, let key), .nativeResource(let key):
            guard available.contains(key) else { throw HistoryFailure.invalid }
            referenced.insert(key)
            return snapshot
        default: return snapshot
        }
    }
    @discardableResult
    func store(_ record: RecoveryRecord, destructive: Bool) throws -> Int {
        let span = HistoryInstrumentation.begin("JournalCommit")
        defer { HistoryInstrumentation.end("JournalCommit", span) }
        try fault?("beforeTransaction")
        let db = try connection(record.id)
        if let latest = revisions[record.id], latest > (record.journalRevision ?? 0) { return latest }
        let entries = (record.history.retired ?? []) + record.history.entries
        let ids = Set(entries.map(\.id))
        if knownEntries[record.id] == nil {
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id FROM journal_entries", -1, &query, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
            var existing = Set<UUID>()
            while sqlite3_step(query) == SQLITE_ROW {
                if let text = sqlite3_column_text(query, 0), let id = UUID(uuidString: String(cString: text)) { existing.insert(id) }
            }
            sqlite3_finalize(query)
            knownEntries[record.id] = existing
        }
        if knownAssets[record.id] == nil {
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id FROM journal_assets WHERE id LIKE 'asset-%'", -1, &query, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
            var existing = Set<String>()
            while sqlite3_step(query) == SQLITE_ROW {
                if let text = sqlite3_column_text(query, 0) { existing.insert(String(cString: text)) }
            }
            sqlite3_finalize(query)
            knownAssets[record.id] = existing
        }
        var available = knownAssets[record.id] ?? []
        let previous = knownEntries[record.id] ?? []
        let replace = destructive || !previous.isSubset(of: ids) || (record.history.baselineID != nil && baselineIDs[record.id] != record.history.baselineID)
        try sql(db, "BEGIN IMMEDIATE")
        do {
            if !initialized.contains(record.id) {
                try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: record.history.baseline, key: "baseline")
                try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: record.history.sourceBaseline ?? record.history.baseline, key: "source")
                if let source = record.imageSource { try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: source, key: "image") }
            }
            if replace {
                try sql(db, "DELETE FROM journal_entries; DELETE FROM journal_meta;")
                try put(db, "INSERT OR REPLACE INTO journal_assets(id,payload) VALUES(?,?)", data: record.history.baseline, key: "baseline")
                // No legacy fallback is allowed to resurrect a confirmed deleted branch.
                try sql(db, "CREATE TABLE IF NOT EXISTS recovery(id INTEGER PRIMARY KEY,payload BLOB NOT NULL); DELETE FROM recovery;")
            }
            var referenced = Set<String>()
            for (index, original) in entries.enumerated() where replace || !previous.contains(original.id) {
                var entry = original
                if var operation = entry.operation {
                    operation.changes = try operation.changes.map { change in
                        .init(page: change.page, id: change.id,
                              before: try archive(change.before, db: db, referenced: &referenced, available: &available),
                              after: try archive(change.after, db: db, referenced: &referenced, available: &available),
                              beforeIndex: change.beforeIndex, afterIndex: change.afterIndex)
                    }
                    entry.operation = operation
                }
                try put(db, "INSERT OR REPLACE INTO journal_entries(id,ordinal,payload) VALUES(?,?,?)", data: JSONEncoder().encode(entry), key: entry.id.uuidString, ordinal: index)
            }
            if replace {
                var query: OpaquePointer?
                sqlite3_prepare_v2(db, "SELECT id FROM journal_assets WHERE id LIKE 'asset-%'", -1, &query, nil)
                var obsolete: [String] = []
                while sqlite3_step(query) == SQLITE_ROW {
                    if let key = sqlite3_column_text(query, 0) {
                        let name = String(cString: key)
                        if !referenced.contains(name) { obsolete.append(name) }
                    }
                }
                sqlite3_finalize(query)
                for name in obsolete {
                    var deletion: OpaquePointer?
                    sqlite3_prepare_v2(db, "DELETE FROM journal_assets WHERE id=?", -1, &deletion, nil)
                    sqlite3_bind_text(deletion, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    guard sqlite3_step(deletion) == SQLITE_DONE else { sqlite3_finalize(deletion); throw HistoryFailure.invalid }
                    sqlite3_finalize(deletion)
                    available.remove(name)
                }
            }
            if let data = record.history.checkpointData, let state = record.history.checkpointState, checkpoints[record.id] != state {
                try put(db, "INSERT OR REPLACE INTO journal_assets(id,payload) VALUES(?,?)", data: data, key: "checkpoint")
            } else if replace && record.history.checkpointState == nil { try sql(db, "DELETE FROM journal_assets WHERE id='checkpoint'") }
            var metadata = record
            metadata.history.checkpointData = nil
            metadata.version = 2
            metadata.history.baseline = Data()
            metadata.history.sourceBaseline = nil
            metadata.history.retired = []
            metadata.history.entries = []
            metadata.imageSource = nil
            // Retired operations precede the visible timeline; keep its boundary independently.
            let floor = record.history.retired?.count ?? 0
            try put(db, "INSERT OR REPLACE INTO journal_assets(id,payload) VALUES(?,?)", data: JSONEncoder().encode(floor), key: "floor")
            try put(db, "INSERT OR REPLACE INTO journal_meta(id,payload) VALUES(1,?)", data: JSONEncoder().encode(metadata))
            // The converted operation stream is verified before it reaches this store.
            // Its first commit switches readers to v2 and removes the obsolete v1 payload atomically.
            if !initialized.contains(record.id) {
                try sql(db, "CREATE TABLE IF NOT EXISTS recovery(id INTEGER PRIMARY KEY,payload BLOB NOT NULL); DELETE FROM recovery;")
            }
            try fault?("beforeCommit")
            try sql(db, "COMMIT")
            try fault?("afterCommit")
            initialized.insert(record.id)
            baselineIDs[record.id] = record.history.baselineID
            revisions[record.id] = record.journalRevision ?? 0
            checkpoints[record.id] = record.history.checkpointState
            knownEntries[record.id] = ids
            knownAssets[record.id] = available
            return record.journalRevision ?? 0
        } catch { try? sql(db, "ROLLBACK"); throw error }
    }
    static func readV2(_ folder: URL, metadataOnly: Bool = false) throws -> RecoveryRecord? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(folder.appendingPathComponent("session.sqlite").path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }; return nil
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        func values(_ query: String) -> [Data] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            var result: [Data] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let bytes = sqlite3_column_blob(statement, 0) { result.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))) }
            }
            return result
        }
        guard let bytes = values("SELECT payload FROM journal_meta WHERE id=1").first else { return nil }
        var record = try JSONDecoder().decode(RecoveryRecord.self, from: bytes)
        if metadataOnly { return record }
        guard record.version == 2, let baseline = values("SELECT payload FROM journal_assets WHERE id='baseline'").first else { throw HistoryFailure.invalid }
        record.history.baseline = baseline
        if record.history.checkpointState != nil { record.history.checkpointData = values("SELECT payload FROM journal_assets WHERE id='checkpoint'").first }
        record.history.sourceBaseline = values("SELECT payload FROM journal_assets WHERE id='source'").first
        record.imageSource = values("SELECT payload FROM journal_assets WHERE id='image'").first
        var assets: [String: Data] = [:]
        func resource(_ key: String) throws -> Data {
            if let data = assets[key] { return data }
            // Keys are generated from SHA-256, never supplied by a SQL interpolation caller.
            guard key.hasPrefix("asset-"), key.dropFirst(6).allSatisfy({ $0.isHexDigit }),
                  let data = values("SELECT payload FROM journal_assets WHERE id='" + key + "'").first else { throw HistoryFailure.invalid }
            assets[key] = data
            return data
        }
        func expand(_ value: AnnotationSnapshot?) throws -> AnnotationSnapshot? {
            switch value {
            case .drawingResource(var drawing, let key): drawing.signaturePNG = try resource(key); return .drawing(drawing)
            case .nativeResource(let key): return .native(try resource(key))
            default: return value
            }
        }
        let entries = try values("SELECT payload FROM journal_entries ORDER BY ordinal").map { bytes in
            var entry = try JSONDecoder().decode(HistoryAction.self, from: bytes)
            if var operation = entry.operation {
                operation.changes = try operation.changes.map { .init(page: $0.page, id: $0.id, before: try expand($0.before), after: try expand($0.after), beforeIndex: $0.beforeIndex, afterIndex: $0.afterIndex) }
                entry.operation = operation
            }
            return entry
        }
        let floor = try values("SELECT payload FROM journal_assets WHERE id='floor'").first.map { try JSONDecoder().decode(Int.self, from: $0) } ?? 0
        guard floor >= 0, floor <= entries.count, record.history.cursor >= 0, record.history.cursor <= entries.count - floor else { throw HistoryFailure.invalid }
        record.history.retired = Array(entries.prefix(floor))
        record.history.entries = Array(entries.dropFirst(floor))
        if let bytes = values("SELECT payload FROM journal_save WHERE id=1").first,
           let intent = try? JSONDecoder().decode([String: String].self, from: bytes),
           let path = intent["url"], let digest = intent["digest"], let state = intent["state"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)), ImageDocumentIO.digest(data) == digest {
            record.sourceDigest = digest
            record.history.savedDigest = state
            let destination = URL(fileURLWithPath: path)
            record.file = RecentDocument(url: destination.lastPathComponent == "annotations.pdf" ? destination.deletingLastPathComponent() : destination)
            record.needsRecovery = record.history.currentDigest != state || record.draftDrawing != nil || !record.commentDraft.isEmpty
        }
        return record
    }
    static func readLegacy(_ folder: URL, metadataOnly: Bool) throws -> RecoveryRecord? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(folder.appendingPathComponent("session.sqlite").path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }; return nil
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT payload FROM recovery ORDER BY id", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let pointer = sqlite3_column_blob(statement, 0),
                  var record = try? JSONDecoder().decode(RecoveryRecord.self, from: Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0)))), record.version == 1 else { continue }
            if metadataOnly {
                record.history.baseline = Data(); record.history.entries = []; record.imageSource = nil
            }
            return record
        }
        throw HistoryFailure.invalid
    }
    deinit { for db in connections.values { sqlite3_close(db) } }
    func intent(_ id: UUID, url: URL, digest: String, state: String) throws {
        let db = try connection(id)
        try sql(db, "CREATE TABLE IF NOT EXISTS journal_save(id INTEGER PRIMARY KEY,payload BLOB NOT NULL)")
        let data = try JSONEncoder().encode(["url": url.path, "digest": digest, "state": state])
        try put(db, "INSERT OR REPLACE INTO journal_save(id,payload) VALUES(1,?)", data: data)
    }
    func recordIntent(_ id: UUID, url: URL, digest: String, state: String) throws {
        try queue.sync { try intent(id, url: url, digest: digest, state: state) }
    }
    func close(_ id: UUID) {
        if let db = connections.removeValue(forKey: id) { sqlite3_close(db) }
        knownEntries.removeValue(forKey: id); knownAssets.removeValue(forKey: id); initialized.remove(id)
        baselineIDs.removeValue(forKey: id); revisions.removeValue(forKey: id); checkpoints.removeValue(forKey: id)
    }
}

nonisolated struct HistoryAcknowledgement: Sendable {
    let session: UUID
    let generation: UUID?
    let durableRevision: Int
}

actor HistoryJournal {
    static let shared = HistoryJournal(root: RecoveryStore.shared.root)
    private let database: JournalDatabase
    private let pdfWorker: JournalDatabase
    init(root: URL, fault: (@Sendable (String) throws -> Void)? = nil) { database = JournalDatabase(root: root, fault: fault); pdfWorker = JournalDatabase(root: root, fault: fault) }
    @discardableResult
    func save(_ record: RecoveryRecord, destructive: Bool = false, generation: UUID? = nil) async throws -> HistoryAcknowledgement {
        var value = record
        if value.version == 1 {
            value.sourceDigest = value.sourceDigest ?? value.history.savedDigest
            value.history = try await pdfWorker.run { _ in try HistoryCodec.migrate(record.history) }
            value.version = 2
        }
        let snapshot = value
        let revision = try await database.run { try $0.store(snapshot, destructive: destructive) }
        return HistoryAcknowledgement(session: record.id, generation: generation, durableRevision: revision)
    }
    func load(_ file: URL) async throws -> RecoveryRecord? {
        let root = database.root
        let loaded = try await database.run { _ -> RecoveryRecord? in
            let store = RecoveryStore(root: root)
            let records = try store.records(metadataOnly: true)
            guard let summary = records.first(where: { $0.discardedAt == nil && ImageDocumentIO.sameFile($0.file.url, file) }),
                  let record = try store.record(summary.id), !record.needsRecovery else { return nil }
            return record
        }
        guard var record = loaded else { return nil }
        if record.version == 1 {
            record.sourceDigest = record.sourceDigest ?? record.history.savedDigest
            let legacy = record.history
            record.history = try await pdfWorker.run { _ in try HistoryCodec.migrate(legacy) }
            record.version = 2
        }
        return record
    }
    func materialize(_ history: DocumentHistory) async throws -> Data {
        try await pdfWorker.run { worker in
            try worker.boundary("beforeMaterialize")
            return try HistoryCodec.materialize(history)
        }
    }
    func writeSource(record: RecoveryRecord, target: URL, expected: Data?, comments: CommentState,
                     commentURL: URL, image: ImageDocumentIO.Payload?, requiresIntent: Bool = true) async throws -> Data {
        let store = database
        return try await pdfWorker.run { worker in
            try worker.boundary("beforeSourceWrite")
            let document = try HistoryCodec.render(record.history)
            return try SourceWriteCoordinator.withAccess(target) {
                let access = target.startAccessingSecurityScopedResource()
                defer { if access { target.stopAccessingSecurityScopedResource() } }
                let destination = image == nil ? target : target.appendingPathComponent("annotations.pdf")
                if let expected {
                    let actual = try Data(contentsOf: destination)
                    guard SourceWriteCoordinator.accepts(actual, expected: expected, at: destination) else { throw CocoaError(.fileWriteFileExists) }
                }
                let latest = requiresIntent ? (try? Data(contentsOf: commentURL)).flatMap { try? JSONDecoder().decode(CommentState.self, from: $0) } ?? comments : comments
                CommentIO.apply(latest.comments, to: document)
                let data = try HistoryCodec.encode(document)
                let digest = ImageDocumentIO.digest(data)
                if requiresIntent {
                    try store.recordIntent(record.id, url: destination, digest: digest, state: record.history.currentDigest ?? record.history.savedDigest)
                }
                if let image {
                    try ImageDocumentIO.writePackage(.init(source: image.source, pdf: data, metadata: image.metadata), to: target)
                } else { try data.write(to: target, options: .atomic) }
                SourceWriteCoordinator.didWrite(data, to: destination, digest: digest)
                return data
            }
        }
    }
    func export(_ history: DocumentHistory, comments: CommentState, to url: URL, asPDF: Bool) async throws {
        try await pdfWorker.run { _ in
            let document = try HistoryCodec.render(history)
            CommentIO.apply(comments.comments, to: document)
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let output: Data
            if asPDF {
                output = try HistoryCodec.encode(document)
            } else {
                guard let page = document.page(at: 0) else { throw HistoryFailure.invalid }
                let rotation = page.rotation
                let drawings = page.annotations.compactMap { annotation in PDFDrawing.read(annotation).map { (annotation, $0) } }
                for (annotation, _) in drawings { annotation.shouldDisplay = false }
                page.rotation = 0
                let bounds = page.bounds(for: .mediaBox)
                let size = rotation % 180 != 0 ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
                guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw HistoryFailure.invalid }
                switch rotation {
                case 90: context.translateBy(x: 0, y: size.height); context.rotate(by: -.pi / 2)
                case 180: context.translateBy(x: size.width, y: size.height); context.rotate(by: .pi)
                case 270: context.translateBy(x: size.width, y: 0); context.rotate(by: .pi / 2)
                default: break
                }
                page.draw(with: .mediaBox, to: context)
                for (_, drawing) in drawings { drawing.drawAppearance(in: context) }
                guard let image = context.makeImage(),
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw HistoryFailure.invalid }
                output = data
            }
            try output.write(to: url, options: .atomic)
        }
    }
    func close(_ id: UUID) async { _ = try? await database.run { $0.close(id) } }
}
