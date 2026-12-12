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
    private func sql(_ db: OpaquePointer, _ text: String) throws {
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db))) }
    }
    private func folder(for id: UUID) -> URL {
        let trash = root.appendingPathComponent("Trash/" + id.uuidString)
        return FileManager.default.fileExists(atPath: trash.path) ? trash : root.appendingPathComponent(id.uuidString)
    }

    private func connection(_ id: UUID) throws -> OpaquePointer {
        if let db = connections[id] { return db }
        let folder = folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open(folder.appendingPathComponent("session-v3.sqlite").path, &handle) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw HistoryFailure.storage("Cannot open the recovery journal.")
        }
        do {
            try sql(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON; PRAGMA user_version=3; CREATE TABLE IF NOT EXISTS journal_meta(id INTEGER PRIMARY KEY,payload BLOB NOT NULL); CREATE TABLE IF NOT EXISTS journal_head(id INTEGER PRIMARY KEY,revision INTEGER NOT NULL,payload BLOB NOT NULL); CREATE TABLE IF NOT EXISTS journal_assets(id TEXT PRIMARY KEY,payload BLOB NOT NULL); CREATE TABLE IF NOT EXISTS journal_entries(id TEXT PRIMARY KEY,ordinal INTEGER NOT NULL,payload BLOB NOT NULL);")
            sqlite3_busy_timeout(db, 1000)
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
        if let key {
            guard sqlite3_bind_text(statement, index, key, -1, transient) == SQLITE_OK else { throw HistoryFailure.invalid }
            index += 1
        }
        if let ordinal {
            guard sqlite3_bind_int64(statement, index, Int64(ordinal)) == SQLITE_OK else { throw HistoryFailure.invalid }
            index += 1
        }
        let status = data.withUnsafeBytes { bytes in
            let bind = data.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0)
                : sqlite3_bind_blob64(statement, index, bytes.baseAddress, UInt64(bytes.count), transient)
            guard bind == SQLITE_OK else { return bind }
            return sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db))) }
    }
    private func archive(_ snapshot: AnnotationSnapshot?, artifacts: RecoveryArtifacts, newAssets: inout [String: Data], referenced: inout Set<String>, available: inout Set<String>) throws -> AnnotationSnapshot? {
        guard let snapshot else { return nil }
        switch snapshot {
        case .drawing(var drawing):
            guard let png = drawing.signaturePNG else { return snapshot }
            let key = "asset-" + ImageDocumentIO.digest(png)
            referenced.insert(key)
            if !available.contains(key) {
                newAssets[key] = try artifacts.publish(png, fingerprint: String(key.dropFirst(6)))
                available.insert(key)
            }
            drawing.signaturePNG = nil
            return .drawingResource(drawing, key)
        case .native(let bytes):
            let key = "asset-" + ImageDocumentIO.digest(bytes)
            referenced.insert(key)
            if !available.contains(key) {
                newAssets[key] = try artifacts.publish(bytes, fingerprint: String(key.dropFirst(6)))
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
        let artifacts = RecoveryArtifacts(folder: folder(for: record.id))
        return try artifacts.withAccess { try store(record, destructive: destructive, artifacts: artifacts) }
    }

    private func store(_ record: RecoveryRecord, destructive: Bool, artifacts: RecoveryArtifacts) throws -> Int {
        let span = HistoryInstrumentation.begin("JournalCommit")
        defer { HistoryInstrumentation.end("JournalCommit", span) }
        try fault?("beforeTransaction")
        let db = try connection(record.id)
        let revision = record.journalRevision ?? 0
        guard revision >= 0 else { throw HistoryFailure.invalid }
        let entries = (record.history.retired ?? []) + record.history.entries
        let ids = Set(entries.map(\.id))
        guard ids.count == entries.count, record.history.cursor >= 0, record.history.cursor <= record.history.entries.count else {
            throw HistoryFailure.invalid
        }
        var metadata = record
        metadata.history.checkpointData = nil
        metadata.version = 3
        metadata.history.baseline = Data()
        metadata.history.sourceBaseline = nil
        metadata.history.retired = []
        metadata.history.entries = []
        metadata.imageSource = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let meta = try encoder.encode(metadata)
        var signature = meta
        signature.append(try encoder.encode(entries.map(\.id)))
        signature.append(try encoder.encode(record.history.retired?.count ?? 0))
        let seal = Data(ImageDocumentIO.digest(signature).utf8)
        if let latestBytes = try Self.blobRows(db, "SELECT revision FROM journal_head WHERE id=1").first,
           let latest = Int(String(decoding: latestBytes, as: UTF8.self)) {
            guard revision >= latest else { throw HistoryFailure.storage("Rejected an older recovery revision.") }
            if revision == latest {
                guard try Self.blobRows(db, "SELECT payload FROM journal_head WHERE id=1").first == seal else {
                    throw HistoryFailure.storage("Conflicting recovery updates used the same revision.")
                }
                return revision
            }
            if let cached = revisions[record.id], cached != latest {
                knownEntries.removeValue(forKey: record.id)
                knownAssets.removeValue(forKey: record.id)
                baselineIDs.removeValue(forKey: record.id)
                checkpoints.removeValue(forKey: record.id)
            }
        }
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
        let initial = !initialized.contains(record.id)
        let baseline = initial || replace ? try artifacts.publish(record.history.baseline) : nil
        let immutableSource: Data?
        if initial, let baseline {
            if let source = record.history.sourceBaseline, source != record.history.baseline {
                immutableSource = try artifacts.publish(source)
            } else { immutableSource = baseline }
        } else { immutableSource = nil }
        let image = initial ? try record.imageSource.map { try artifacts.publish($0) } : nil
        let checkpoint = checkpoints[record.id] != record.history.checkpointState
            ? try record.history.checkpointData.map { try artifacts.publish($0) } : nil
        var referenced = Set<String>()
        var newAssets: [String: Data] = [:]
        var payloads: [(UUID, Int, Data)] = []
        for (index, original) in entries.enumerated() where replace || !previous.contains(original.id) {
            var entry = original
            if var operation = entry.operation {
                operation.changes = try operation.changes.map { change in
                    .init(page: change.page, id: change.id,
                        before: try archive(change.before, artifacts: artifacts, newAssets: &newAssets, referenced: &referenced, available: &available),
                        after: try archive(change.after, artifacts: artifacts, newAssets: &newAssets, referenced: &referenced, available: &available),
                        beforeIndex: change.beforeIndex, afterIndex: change.afterIndex)
                }
                entry.operation = operation
            }
            payloads.append((entry.id, index, try encoder.encode(entry)))
        }
        try fault?("afterArtifactPublication")
        try sql(db, "BEGIN IMMEDIATE")
        do {
            if replace { try sql(db, "DELETE FROM journal_entries") }
            if let baseline {
                let mode = replace ? "REPLACE" : "IGNORE"
                try put(db, "INSERT OR " + mode + " INTO journal_assets(id,payload) VALUES(?,?)", data: baseline, key: "baseline")
            }
            if let immutableSource { try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: immutableSource, key: "source") }
            if let image { try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: image, key: "image") }
            for (key, bytes) in newAssets {
                try put(db, "INSERT OR IGNORE INTO journal_assets(id,payload) VALUES(?,?)", data: bytes, key: key)
            }
            for (id, index, bytes) in payloads {
                try put(db, "INSERT OR REPLACE INTO journal_entries(id,ordinal,payload) VALUES(?,?,?)", data: bytes, key: id.uuidString, ordinal: index)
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
            if let checkpoint {
                try put(db, "INSERT OR REPLACE INTO journal_assets(id,payload) VALUES(?,?)", data: checkpoint, key: "checkpoint")
            } else if record.history.checkpointState == nil && (initial || checkpoints[record.id] != nil) { try sql(db, "DELETE FROM journal_assets WHERE id='checkpoint'") }
            // Retired operations precede the visible timeline; keep its boundary independently.
            let floor = record.history.retired?.count ?? 0
            try put(db, "INSERT OR REPLACE INTO journal_assets(id,payload) VALUES(?,?)", data: JSONEncoder().encode(floor), key: "floor")
            try put(db, "INSERT OR REPLACE INTO journal_meta(id,payload) VALUES(1,?)", data: meta)
            try put(db, "INSERT OR REPLACE INTO journal_head(id,revision,payload) VALUES(1,?,?)", data: seal, ordinal: revision)
            try fault?("beforeCommit")
            try sql(db, "COMMIT")
            initialized.insert(record.id)
            baselineIDs[record.id] = record.history.baselineID
            revisions[record.id] = revision
            checkpoints[record.id] = record.history.checkpointState
            knownEntries[record.id] = ids
            knownAssets[record.id] = available
            try fault?("afterCommit")
            for ledger in FileCommitLedger.read(root: root, session: record.id)
                where ledger.fingerprint == record.sourceDigest && ledger.state == record.history.savedDigest && ledger.target.url == record.file.url {
                try? FileManager.default.removeItem(at: ledger.location(root: root, session: record.id))
            }
            if initial || replace || checkpoint != nil {
                try? artifacts.prune(keeping: Self.blobRows(db, "SELECT payload FROM journal_assets WHERE id!='floor'"))
            }
            return revision
        } catch { try? sql(db, "ROLLBACK"); throw error }
    }

    private static func blobRows(_ db: OpaquePointer, _ query: String) throws -> [Data] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var result: [Data] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                if let bytes = sqlite3_column_blob(statement, 0) {
                    result.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
                } else { result.append(Data()) }
            default: throw HistoryFailure.storage(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    static func readJournal(_ folder: URL, version: Int, metadataOnly: Bool = false) throws -> RecoveryRecord? {
        if version == 3 && !metadataOnly {
            let artifacts = RecoveryArtifacts(folder: folder)
            return try artifacts.withAccess { try readJournalUnlocked(folder, version: version, metadataOnly: false) }
        }
        return try readJournalUnlocked(folder, version: version, metadataOnly: metadataOnly)
    }

    private static func readJournalUnlocked(_ folder: URL, version: Int, metadataOnly: Bool) throws -> RecoveryRecord? {
        let url = folder.appendingPathComponent(version == 3 ? "session-v3.sqlite" : "session.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw HistoryFailure.storage("Cannot read the recovery journal.")
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw HistoryFailure.invalid }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        func values(_ query: String) throws -> [Data] {
            try blobRows(db, query)
        }
        func hasTable(_ name: String) throws -> Bool {
            try !values("SELECT name FROM sqlite_master WHERE type='table' AND name='" + name + "'").isEmpty
        }
        guard try hasTable("journal_meta"), let bytes = try values("SELECT payload FROM journal_meta WHERE id=1").first else { return nil }
        var record = try JSONDecoder().decode(RecoveryRecord.self, from: bytes)
        guard record.version == version, (record.journalRevision ?? 0) >= 0 else { throw HistoryFailure.invalid }
        let root = folder.deletingLastPathComponent().lastPathComponent == "Trash"
            ? folder.deletingLastPathComponent().deletingLastPathComponent() : folder.deletingLastPathComponent()
        var reconciledState: String?
        if record.discardedAt == nil {
            for ledger in FileCommitLedger.read(root: root, session: record.id) {
                if reconcile(&record, receipt: ledger) { reconciledState = ledger.state; break }
            }
        }
        if metadataOnly { return record }
        let artifacts = RecoveryArtifacts(folder: folder)
        func asset(_ id: String) throws -> Data? {
            guard let raw = try values("SELECT payload FROM journal_assets WHERE id='" + id + "'").first else { return nil }
            return try version == 3 ? artifacts.read(raw) : raw
        }
        guard let baseline = try asset("baseline") else { throw HistoryFailure.invalid }
        record.history.baseline = baseline
        if record.history.checkpointState != nil {
            guard let checkpoint = try asset("checkpoint") else { throw HistoryFailure.invalid }
            record.history.checkpointData = checkpoint
        }
        record.history.sourceBaseline = try asset("source")
        record.imageSource = try asset("image")
        if version == 3 && record.history.sourceBaseline == nil { throw HistoryFailure.invalid }
        if record.imageMetadata != nil && record.imageSource == nil { throw HistoryFailure.invalid }
        var assets: [String: Data] = [:]
        func resource(_ key: String) throws -> Data {
            if let data = assets[key] { return data }
            // Keys are generated from SHA-256, never supplied by a SQL interpolation caller.
            guard key.hasPrefix("asset-"), key.dropFirst(6).allSatisfy({ $0.isHexDigit }),
                  let data = try asset(key) else { throw HistoryFailure.invalid }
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
        if version == 2, try hasTable("journal_save"), let bytes = try values("SELECT payload FROM journal_save WHERE id=1").first,
           let intent = try? JSONDecoder().decode([String: String].self, from: bytes),
           let path = intent["url"], let digest = intent["digest"], let state = intent["state"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)), ImageDocumentIO.digest(data) == digest {
            record.sourceDigest = digest
            record.history.savedDigest = state
            let destination = URL(fileURLWithPath: path)
            record.file = RecentDocument(url: destination.lastPathComponent == "annotations.pdf" ? destination.deletingLastPathComponent() : destination)
            record.needsRecovery = record.history.currentDigest != state || record.draftDrawing != nil || !record.commentDraft.isEmpty
        }
        if let reconciledState {
            record.needsRecovery = record.history.currentDigest != reconciledState || record.draftDrawing != nil || !record.commentDraft.isEmpty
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
    private static func reconcile(_ record: inout RecoveryRecord, receipt: FileCommitLedger) -> Bool {
        guard receipt.revision >= (record.fileCommitRevision ?? 0), let url = try? receipt.target.resolveURL() else { return false }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let payload = ImageDocumentIO.isPackage(url) ? url.appendingPathComponent("annotations.pdf") : url
        guard let data = try? Data(contentsOf: payload, options: .mappedIfSafe), ImageDocumentIO.digest(data) == receipt.fingerprint else { return false }
        record.sourceDigest = receipt.fingerprint
        record.fileCommitRevision = receipt.revision
        record.history.savedDigest = receipt.state
        record.file = receipt.target
        if record.history.cursor == 0 {
            record.needsRecovery = record.history.currentDigest != receipt.state || record.draftDrawing != nil || !record.commentDraft.isEmpty
        }
        return true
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
    nonisolated let saveService: SaveService
    private let fault: (@Sendable (String) throws -> Void)?

    init(root: URL, fault: (@Sendable (String) throws -> Void)? = nil) {
        database = JournalDatabase(root: root, fault: fault)
        saveService = SaveService(root: root, fault: fault)
        self.fault = fault
    }
    @discardableResult
    func save(_ record: RecoveryRecord, destructive: Bool = false, generation: UUID? = nil) async throws -> HistoryAcknowledgement {
        var value = record
        if value.version == 1 {
            value.sourceDigest = value.sourceDigest ?? value.history.savedDigest
            value.history = try await PDFEngine.run(.migration) { try HistoryCodec.migrate(record.history) }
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
            for summary in records.sorted(by: { $0.updatedAt > $1.updatedAt }) where summary.discardedAt == nil && summary.standaloneSnapshotURL == nil && ImageDocumentIO.sameFile(summary.file.url, file) {
                if let record = try? store.record(summary.id), !record.needsRecovery { return record }
            }
            return nil
        }
        guard var record = loaded else { return nil }
        if record.version == 1 {
            record.sourceDigest = record.sourceDigest ?? record.history.savedDigest
            let legacy = record.history
            record.history = try await PDFEngine.run(.migration) { try HistoryCodec.migrate(legacy) }
            record.version = 2
        }
        return record
    }
    func materialize(_ history: DocumentHistory) async throws -> Data {
        let fault = self.fault
        return try await PDFEngine.run(.maintenance) {
            try fault?("beforeMaterialize")
            return try HistoryCodec.materialize(history)
        }
    }
    func export(_ history: DocumentHistory, comments: CommentState, to url: URL, asPDF: Bool) async throws {
        try await PDFEngine.run(.interactive) {
            let document = try HistoryCodec.render(history)
            CommentIO.apply(comments, to: document)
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
