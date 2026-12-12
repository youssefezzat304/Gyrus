import Foundation
import PDFKit
import Darwin

nonisolated struct DocumentStateID: Hashable, Codable, Sendable {
    let rawValue: String
}

nonisolated struct FileCommitReceipt: Sendable {
    let state: DocumentStateID
    let data: Data
    let fingerprint: String
    let destination: URL
    let destinationVersion: DestinationVersion
    let warning: String?
}

nonisolated struct SaveRequest: Sendable {
    let session: UUID
    let generation: UUID
    let history: DocumentHistory
    let state: DocumentStateID
    let revision: Int
    let comments: CommentState
    let commentRevision: Int
    let destination: URL
    let expectedData: Data?
    let selectedVersion: DestinationVersion?
    let image: ImageDocumentIO.Payload?
    let emergencyPDF: Data?
}

nonisolated struct FileCommitLedger: Codable, Sendable {
    var id = UUID()
    let target: RecentDocument
    let fingerprint: String
    let state: String
    let revision: Int

    private static func folder(root: URL, session: UUID) -> URL {
        root.appendingPathComponent("Commits").appendingPathComponent(session.uuidString)
    }

    func location(root: URL, session: UUID) -> URL {
        Self.folder(root: root, session: session).appendingPathComponent(id.uuidString + ".json")
    }

    func prepare(root: URL, session: UUID) throws {
        let url = location(root: root, session: session)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    static func read(root: URL, session: UUID) -> [Self] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(root: root, session: session),
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let ordered = files.compactMap { url -> (Date, URL)? in
            guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return (date, url)
        }.sorted { $0.0 > $1.0 }
        return ordered.compactMap { _, url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
    }
}

nonisolated struct SaveService: Sendable {
    let root: URL
    let fault: (@Sendable (String) throws -> Void)?

    func write(_ request: SaveRequest) async throws -> FileCommitReceipt {
        try await PDFEngine.run(.interactive) {
            try fault?("beforeSourceWrite")
            let destination = request.destination
            let access = destination.startAccessingSecurityScopedResource()
            defer { if access { destination.stopAccessingSecurityScopedResource() } }
            let payload = request.image == nil ? destination : destination.appendingPathComponent("annotations.pdf")
            let expected: DestinationVersion
            if let bytes = request.expectedData {
                let version = DestinationVersion(destination, package: request.image != nil)
                let actual = try Data(contentsOf: payload, options: .mappedIfSafe)
                guard actual == bytes else { throw FileCommitFailure.externalChange }
                if let image = request.image {
                    let original = try Data(contentsOf: destination.appendingPathComponent("original.image"), options: .mappedIfSafe)
                    let metadata = try Data(contentsOf: destination.appendingPathComponent("manifest.json"))
                    guard original == image.source, try JSONDecoder().decode(ImageDocumentIO.Metadata.self, from: metadata) == image.metadata else {
                        throw FileCommitFailure.externalChange
                    }
                }
                guard version == DestinationVersion(destination, package: request.image != nil) else { throw FileCommitFailure.externalChange }
                expected = version
            } else {
                expected = request.selectedVersion ?? DestinationVersion(container: nil)
            }

            let data: Data
            let digest: String
            if request.emergencyPDF == nil, let cached = RecoverySnapshot.compatiblePDF(root: root, request: request) {
                (data, digest) = cached
            } else {
                let document: PDFDocument
                if let bytes = request.emergencyPDF {
                    guard let live = PDFDocument(data: bytes) else { throw HistoryFailure.invalid }
                    document = live
                } else { document = try HistoryCodec.render(request.history) }
                CommentIO.apply(request.comments, to: document)
                data = try HistoryCodec.encode(document)
                guard document.pageCount > 0, let verified = PDFDocument(data: data), verified.pageCount == document.pageCount else {
                    throw HistoryFailure.invalid
                }
                digest = ImageDocumentIO.digest(data)
            }
            let ledger = FileCommitLedger(target: RecentDocument(url: destination), fingerprint: digest, state: request.state.rawValue, revision: request.revision)
            let stage = try FileCommitCoordinator.stage(data, image: request.image, at: destination)
            defer { try? FileManager.default.removeItem(at: stage.deletingLastPathComponent()) }
            var warning: String?
            if request.emergencyPDF == nil {
                do { try ledger.prepare(root: root, session: request.session) }
                catch { warning = "Save recovery metadata could not be written. \(error.localizedDescription)" }
            }
            let ledgerURL = ledger.location(root: root, session: request.session)
            do { try fault?("beforeSourceReplacement") }
            catch { try? FileManager.default.removeItem(at: ledgerURL); throw error }
            do { try FileCommitCoordinator.replace(stage, destination: destination, expected: expected) }
            catch FileCommitFailure.externalChange { try? FileManager.default.removeItem(at: ledgerURL); throw FileCommitFailure.externalChange }
            catch {
                if let actual = try? Data(contentsOf: payload, options: .mappedIfSafe), ImageDocumentIO.digest(actual) == digest {
                    warning = "The PDF was written, but the file provider reported an error. \(error.localizedDescription)"
                } else if expected == DestinationVersion(destination, package: expected.members != nil) {
                    try? FileManager.default.removeItem(at: ledgerURL)
                    throw error
                } else { throw FileCommitFailure.uncertain(ledger.id) }
            }
            do { try fault?("afterSourceReplacement") }
            catch { warning = "The PDF was written, but save bookkeeping did not finish. \(error.localizedDescription)" }
            return FileCommitReceipt(state: request.state, data: data, fingerprint: digest, destination: destination,
                destinationVersion: DestinationVersion(destination, package: request.image != nil), warning: warning)
        }
    }
}

nonisolated struct FileVersion: Equatable, Sendable {
    let fileNumber: UInt64
    let volume: Int32
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int
    let size: Int64

    init?(url: URL) {
        var attributes = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return fstatat(AT_FDCWD, path, &attributes, 0)
        }
        guard result == 0 else { return nil }
        fileNumber = attributes.st_ino
        volume = attributes.st_dev
        modifiedSeconds = attributes.st_mtimespec.tv_sec
        modifiedNanos = attributes.st_mtimespec.tv_nsec
        changedSeconds = attributes.st_ctimespec.tv_sec
        changedNanos = attributes.st_ctimespec.tv_nsec
        size = attributes.st_size
    }
}

nonisolated enum FileCommitFailure: LocalizedError {
    case externalChange
    case uncertain(UUID)

    var errorDescription: String? {
        switch self {
        case .externalChange: "The destination changed while saving. Your edits are still open."
        case .uncertain: "The file provider did not confirm the save. Your edits are still open. Check the destination or save a new copy."
        }
    }
}

nonisolated struct DestinationVersion: Equatable, Sendable {
    let container: FileVersion?
    let members: [FileVersion?]?

    init(container: FileVersion?) {
        self.container = container
        members = nil
    }

    init(_ url: URL, package: Bool) {
        container = FileVersion(url: url)
        members = package ? ["annotations.pdf", "original.image", "manifest.json"].map { FileVersion(url: url.appendingPathComponent($0)) } : nil
    }
}

nonisolated enum FileCommitCoordinator {
    static func stage(_ data: Data, image: ImageDocumentIO.Payload?, at destination: URL) throws -> URL {
        let span = HistoryInstrumentation.begin("FileStage")
        defer { HistoryInstrumentation.end("FileStage", span) }
        let manager = FileManager.default
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        let staged = directory.appendingPathComponent(destination.lastPathComponent)
        do {
            if let image {
                try ImageDocumentIO.writePackage(.init(source: image.source, pdf: data, metadata: image.metadata), to: staged)
            } else {
                try data.write(to: staged)
                let file = try FileHandle(forWritingTo: staged)
                defer { try? file.close() }
                try file.synchronize()
            }
            return staged
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    static func replace(_ staged: URL, destination: URL, expected: DestinationVersion) throws {
        let span = HistoryInstrumentation.begin("DestinationCommit")
        defer { HistoryInstrumentation.end("DestinationCommit", span) }
        let manager = FileManager.default
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: destination, options: .forReplacing, error: &coordinationError) { coordinated in
            result = Result {
                guard DestinationVersion(coordinated, package: expected.members != nil) == expected else { throw FileCommitFailure.externalChange }
                if manager.fileExists(atPath: coordinated.path) {
                    _ = try manager.replaceItemAt(coordinated, withItemAt: staged)
                } else {
                    try manager.moveItem(at: staged, to: coordinated)
                }
            }
        }
        if let result { try result.get() }
        else { throw coordinationError ?? CocoaError(.fileWriteUnknown) }
    }
}
