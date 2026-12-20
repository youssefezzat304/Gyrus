import Foundation
import CryptoKit
import Darwin

nonisolated struct FileVersion: Equatable, Sendable {
    let inode: UInt64
    let volume: Int32
    let modified: timespec
    let changed: timespec
    let size: Int64

    init?(url: URL) {
        var attributes = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return fstatat(AT_FDCWD, path, &attributes, 0)
        }
        guard result == 0 else { return nil }
        inode = attributes.st_ino
        volume = attributes.st_dev
        modified = attributes.st_mtimespec
        changed = attributes.st_ctimespec
        size = attributes.st_size
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inode == rhs.inode && lhs.volume == rhs.volume && lhs.size == rhs.size &&
        lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
        lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

nonisolated struct DestinationVersion: Equatable, Sendable {
    let file: FileVersion?
    let members: [FileVersion?]?
    init(file: FileVersion?, members: [FileVersion?]?) { self.file = file; self.members = members }
    init(_ url: URL, package: Bool) {
        file = FileVersion(url: url)
        members = package ? SaveService.packageMembers.map { FileVersion(url: url.appendingPathComponent($0)) } : nil
    }
}

nonisolated struct SaveRequest: Sendable {
    let revision: UUID
    let destination: URL
    let data: Data
    let image: ImageDocumentIO.Payload?
    let expectedVersion: DestinationVersion
    let previousPDF: Data?
    let saveAs: Bool
}

nonisolated struct SaveReceipt: Sendable {
    let request: SaveRequest
    let version: DestinationVersion
}

nonisolated struct UncertainSave: Sendable {
    let request: SaveRequest
    let previousDigest: [Data]?
}

nonisolated enum SaveOutcome: Sendable {
    case success(SaveReceipt)
    case failure(String)
    case conflict(String)
    case uncertain(UncertainSave)
}

nonisolated enum SaveService {
    static let packageMembers = ["annotations.pdf", "original.image", "manifest.json"]
    private struct Snapshot {
        let version: DestinationVersion
        let digest: [Data]
    }

    @concurrent static func writeAsync(_ request: SaveRequest) async -> SaveOutcome { write(request) }
    @concurrent static func reconcileAsync(_ pending: UncertainSave) async -> SaveOutcome { reconcile(pending) }

    static func write(_ request: SaveRequest, fault: ((String) throws -> Void)? = nil) -> SaveOutcome {
        let url = request.destination
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let package = request.image != nil
        var previous: Snapshot?
        var stage: URL?
        var replacementAttempted = false
        defer { if let stage { try? FileManager.default.removeItem(at: stage.deletingLastPathComponent()) } }
        do {
            guard DestinationVersion(url, package: package) == request.expectedVersion else { return .conflict("The destination changed before saving.") }
            if request.expectedVersion.file != nil {
                previous = try snapshot(url, package: package)
                guard previous?.version == request.expectedVersion else { return .conflict("The destination changed before saving.") }
                if let original = request.previousPDF, previous?.digest.first != digest(original) {
                    return .conflict("The original file changed on disk.")
                }
                if let image = request.image, request.previousPDF != nil {
                    guard previous?.digest.dropFirst().first == digest(image.source),
                          let metadata = try? JSONDecoder().decode(ImageDocumentIO.Metadata.self, from: Data(contentsOf: url.appendingPathComponent("manifest.json"))),
                          metadata.filename == image.metadata.filename, metadata.sourceDigest == image.metadata.sourceDigest else {
                        return .conflict("The original image package changed on disk.")
                    }
                }
            }
            let manager = FileManager.default
            let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
            let staged = directory.appendingPathComponent(url.lastPathComponent)
            stage = staged
            if let image = request.image {
                try ImageDocumentIO.writePackage(.init(source: image.source, pdf: request.data, metadata: image.metadata), to: staged)
            } else {
                try request.data.write(to: staged)
                let file = try FileHandle(forWritingTo: staged)
                defer { try? file.close() }
                try file.synchronize()
            }
            try fault?("beforeReplacement")
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinationError: NSError?
            var result: Result<Void, Error>?
            coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinated in
                result = Result {
                    guard DestinationVersion(coordinated, package: package) == request.expectedVersion else { throw CommitError.conflict }
                    replacementAttempted = true
                    if manager.fileExists(atPath: coordinated.path) {
                        _ = try manager.replaceItemAt(coordinated, withItemAt: staged)
                    } else { try manager.moveItem(at: staged, to: coordinated) }
                }
            }
            guard let result else { throw coordinationError ?? CocoaError(.fileWriteUnknown) }
            try result.get()
            try fault?("afterReplacement")
            return reconcile(.init(request: request, previousDigest: previous?.digest))
        } catch {
            if replacementAttempted { return reconcile(.init(request: request, previousDigest: previous?.digest)) }
            if case CommitError.conflict = error { return .conflict("The destination changed while saving.") }
            return .failure(error.localizedDescription)
        }
    }

    static func reconcile(_ pending: UncertainSave) -> SaveOutcome {
        let request = pending.request
        let url = request.destination
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let actual = try snapshot(url, package: request.image != nil)
            var matches = actual.digest.first == digest(request.data)
            if let image = request.image {
                let metadata = try JSONDecoder().decode(ImageDocumentIO.Metadata.self, from: Data(contentsOf: url.appendingPathComponent("manifest.json")))
                matches = matches && actual.digest.dropFirst().first == digest(image.source) && metadata.filename == image.metadata.filename && metadata.sourceDigest == image.metadata.sourceDigest && metadata.version == image.metadata.version
            }
            guard actual.version == DestinationVersion(url, package: request.image != nil) else { return .uncertain(pending) }
            if matches { return .success(.init(request: request, version: actual.version)) }
            if actual.digest == pending.previousDigest { return .failure("The previous file is still present. The save did not complete.") }
            return .conflict("The destination contains different content. Your working edits are still open.")
        } catch { return .uncertain(pending) }
    }

    private static func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    private static func snapshot(_ url: URL, package: Bool) throws -> Snapshot {
        let version = DestinationVersion(url, package: package)
        guard version.file != nil else { throw CocoaError(.fileReadNoSuchFile) }
        let paths = package ? packageMembers.map { url.appendingPathComponent($0) } : [url]
        let digests = try paths.map { digest(try Data(contentsOf: $0, options: .mappedIfSafe)) }
        guard version == DestinationVersion(url, package: package) else { throw CommitError.conflict }
        return Snapshot(version: version, digest: digests)
    }
    private enum CommitError: Error { case conflict }
}
