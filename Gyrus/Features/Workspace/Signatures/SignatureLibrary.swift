import AppKit
import ImageIO
import SwiftUI

struct SavedSignature: Codable, Identifiable {
    var id = UUID()
    let png: Data
    let createdAt: Date
}

@Observable
final class SignatureLibrary {
    static let shared = SignatureLibrary()
    private(set) var signatures: [SavedSignature] = []
    var error: String?
    private let url: URL

    private init() {
        url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Gyrus/Signatures/library.json")
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                signatures = try JSONDecoder().decode([SavedSignature].self, from: Data(contentsOf: url))
            }
        } catch { self.error = "Saved signatures could not be loaded: \(error.localizedDescription)" }
    }

    @discardableResult
    func add(_ png: Data) -> Bool {
        update(signatures + [SavedSignature(png: png, createdAt: Date())])
    }
    func remove(_ id: UUID) { _ = update(signatures.filter { $0.id != id }) }

    private func update(_ next: [SavedSignature]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            signatures = next
            error = nil
            return true
        } catch {
            self.error = "Signatures could not be saved: \(error.localizedDescription)"
            return false
        }
    }
}

/// Canonical transparent PNGs keep saved signatures independent of fonts and source files.
enum SignatureRaster {
    static func render(size: CGSize, draw: (CGContext) -> Void) -> Data? {
        guard size.width > 0, size.height > 0,
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(context)
        return context.makeImage().flatMap { normalized($0, removal: 0) }
    }

    static func imported(_ url: URL, removal: Double) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary), let data = normalized(image, removal: removal) else {
            throw ImageDocumentIO.failure("Choose an image containing a visible signature.")
        }
        return data
    }

    static func normalized(_ image: CGImage, removal: Double) -> Data? {
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let alpha = Double(bytes[offset + 3]) / 255
                if removal > 0, alpha > 0 {
                    let white = Double(min(bytes[offset], bytes[offset + 1], bytes[offset + 2])) / (255 * alpha)
                    let factor = min(1, max(0, (1 - white) / (removal * 0.4)))
                    for component in 0...3 { bytes[offset + component] = UInt8(Double(bytes[offset + component]) * factor) }
                }
                if bytes[offset + 3] > 8 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY, let rendered = context.makeImage() else { return nil }
        let rect = CGRect(x: max(0, minX - 6), y: max(0, minY - 6),
                          width: min(width, maxX + 7) - max(0, minX - 6),
                          height: min(height, maxY + 7) - max(0, minY - 6))
        guard let cropped = rendered.cropping(to: rect) else { return nil }
        return NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])
    }
}
