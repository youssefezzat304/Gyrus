import AppKit
import CryptoKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct DocumentCapabilities {
    let isImage: Bool
    var paginated: Bool { !isImage }
    var sourceText: Bool { !isImage }
    var outline: Bool { !isImage }
}

/// The PDF is an internal editable canvas; the user's image is never overwritten.
nonisolated enum ImageDocumentIO {
    static let packageType = UTType(exportedAs: "com.youssef.gyrus.image-document", conformingTo: .package)
    static let imageTypes: [UTType] = [.png, .jpeg, .heic, .tiff, .webP]
    static var openTypes: [UTType] { [.pdf, packageType] + imageTypes }
    static func sameFile(_ first: URL?, _ second: URL?) -> Bool {
        guard let first, let second else { return false }
        return first.standardizedFileURL.resolvingSymlinksInPath().path == second.standardizedFileURL.resolvingSymlinksInPath().path
    }
    static func isImage(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return imageTypes.contains { type.conforms(to: $0) }
    }
    static func isPackage(_ url: URL) -> Bool { url.pathExtension.lowercased() == "gyrusimage" }
    static func supports(_ url: URL) -> Bool {
        isImage(url) || isPackage(url) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true
    }

    struct Metadata: Codable, Sendable {
        var version = 1
        let filename: String
        let sourceDigest: String
    }
    struct Payload: Sendable {
        let source: Data
        let pdf: Data
        let metadata: Metadata
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    struct Loaded: Sendable {
        let data: Data
        let image: Payload?
        let packageURL: URL?
        let sourceChanged: Bool
        let version: DestinationVersion
    }

    @concurrent
    static func load(_ url: URL, companion: URL?) async throws -> Loaded {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let version = DestinationVersion(url, package: isPackage(url))
        if isPackage(url) {
            let image = try readPackage(url)
            guard version == DestinationVersion(url, package: true) else { throw failure("The image package changed while opening.") }
            return Loaded(data: image.pdf, image: image, packageURL: url, sourceChanged: false, version: version)
        }
        let data = try Data(contentsOf: url)
        guard version == DestinationVersion(url, package: false) else { throw failure("The file changed while opening.") }
        guard isImage(url) else {
            return Loaded(data: data, image: nil, packageURL: nil, sourceChanged: false, version: version)
        }
        if let companion {
            let access = companion.startAccessingSecurityScopedResource()
            defer { if access { companion.stopAccessingSecurityScopedResource() } }
            let packageVersion = DestinationVersion(companion, package: true)
            let image = try readPackage(companion)
            guard packageVersion == DestinationVersion(companion, package: true) else { throw failure("The image package changed while opening.") }
            return Loaded(data: image.pdf, image: image, packageURL: companion,
                          sourceChanged: digest(data) != image.metadata.sourceDigest, version: packageVersion)
        }
        let image = try decode(data, filename: url.lastPathComponent)
        return Loaded(data: image.pdf, image: image, packageURL: nil, sourceChanged: false, version: version)
    }

    static func decode(_ data: Data, filename: String) throws -> Payload {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              // Avoid an unbounded allocation from a malicious or impractically large image.
              Double(width) * Double(height) <= 150_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height)
              ] as CFDictionary) else { throw failure("This image could not be decoded, or exceeds 150 megapixels.") }
        let size = CGSize(width: image.width, height: image.height)
        guard let page = PDFPage(image: NSImage(cgImage: image, size: size)) else {
            throw failure("This image could not be displayed.")
        }
        page.setBounds(CGRect(origin: .zero, size: size), for: .mediaBox)
        let document = PDFDocument()
        document.insert(page, at: 0)
        guard let pdf = document.dataRepresentation() else { throw failure("Could not create the image canvas.") }
        return Payload(source: data, pdf: pdf, metadata: Metadata(filename: filename, sourceDigest: digest(data)))
    }

    static func readPackage(_ url: URL) throws -> Payload {
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: url.appendingPathComponent("manifest.json")))
        guard metadata.version == 1 else { throw failure("This Gyrus image document requires a newer version of Gyrus.") }
        let source = try Data(contentsOf: url.appendingPathComponent("original.image"))
        let pdf = try Data(contentsOf: url.appendingPathComponent("annotations.pdf"))
        guard digest(source) == metadata.sourceDigest, let document = PDFDocument(data: pdf), document.pageCount == 1 else {
            throw failure("This Gyrus image document is damaged.")
        }
        return Payload(source: source, pdf: pdf, metadata: metadata)
    }

    static func writePackage(_ payload: Payload, to url: URL) throws {
        let package = FileWrapper(directoryWithFileWrappers: [
            "manifest.json": FileWrapper(regularFileWithContents: try JSONEncoder().encode(payload.metadata)),
            "original.image": FileWrapper(regularFileWithContents: payload.source),
            "annotations.pdf": FileWrapper(regularFileWithContents: payload.pdf)
        ])
        try package.write(to: url, options: .atomic, originalContentsURL: nil)
    }

    static func preview(_ url: URL) -> Data? {
        if isPackage(url), let payload = try? readPackage(url), let page = PDFDocument(data: payload.pdf)?.page(at: 0) {
            return page.thumbnail(of: CGSize(width: 224, height: 272), for: .cropBox).tiffRepresentation
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 272
              ] as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
    static func failure(_ text: String) -> NSError { NSError(domain: "Gyrus.Image", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
}

/// Security-scoped links let reopening an original image find its separately saved edits.
enum ImageCompanions {
    static func package(for source: URL) -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key(source)),
              let file = try? JSONDecoder().decode(RecentDocument.self, from: data) else { return nil }
        return try? file.resolveURL()
    }
    static func record(source: URL, package: URL) {
        guard let data = try? JSONEncoder().encode(RecentDocument(url: package)) else { return }
        UserDefaults.standard.set(data, forKey: key(source))
    }
    private static func key(_ url: URL) -> String { "ImageCompanion." + url.standardizedFileURL.absoluteString }
}
