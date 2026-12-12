import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

func check(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fatalError(message) }
}
let app = NSApplication.shared
setbuf(stdout, nil)
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
let context = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.setFillColor(NSColor.red.cgColor)
context.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
context.setFillColor(NSColor.green.cgColor)
context.fill(CGRect(x: 60, y: 0, width: 60, height: 40))
let cgImage = context.makeImage()!
func encoded(_ type: UTType, orientation: Int = 1, frames: Int = 1) -> Data? {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil) else { return nil }
    for _ in 0..<frames {
        CGImageDestinationAddImage(dest, cgImage, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    }
    return CGImageDestinationFinalize(dest) ? data as Data : nil
}
let sourceURL = root.appendingPathComponent("Original.png")
let source = encoded(.png)!
try source.write(to: sourceURL)
defer { UserDefaults.standard.removeObject(forKey: "ImageCompanion." + sourceURL.standardizedFileURL.absoluteString) }
let webP = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
check(try! ImageDocumentIO.decode(webP, filename: "Tiny.webp").pdf.count > 0, "Decode WebP")
let payload = try ImageDocumentIO.decode(source, filename: sourceURL.lastPathComponent)
let document = PDFDocument(data: payload.pdf)!
check(document.pageCount == 1, "Image has a single canvas")
check(document.page(at: 0)!.bounds(for: .mediaBox).size == CGSize(width: 120, height: 80), "Pixel dimensions define 100%")
let tab = OpenedDocument(recentFile: RecentDocument(url: sourceURL), document: document,
                         data: payload.pdf, url: sourceURL, image: payload)
await tab.waitForHistory()
check(tab.capabilities.isImage && !tab.capabilities.sourceText && !tab.capabilities.paginated && !tab.capabilities.outline,
      "Images disable PDF-only capabilities")
check(tab.canAnnotate && tab.canEdit && tab.needsImageSaveLocation, "Images allow editing with separate save")
let page = document.page(at: 0)!
let clearExport = root.appendingPathComponent("Transparency.png")
try await tab.exportImageAsync(to: clearExport, asPDF: false)
let clearBitmap = NSBitmapImageRep(data: try Data(contentsOf: clearExport))!
check(clearBitmap.colorAt(x: 100, y: 1)!.alphaComponent < 0.1, "Transparent image pixels survive PNG export")
let note = PDFDrawing(kind: .note, style: .standard(for: .note), points: [CGPoint(x: 5, y: 5), CGPoint(x: 110, y: 70)], text: "Editable note")
check(tab.editDrawings(on: page, putting: [note]), "Create note")
check(tab.hasChanges && tab.canUndo, "Annotation participates in edit history")
tab.undo()
check(page.annotations.isEmpty && !tab.hasChanges, "Undo removes annotation")
tab.redo()
check(page.annotations.count == 1, "Redo restores annotation")
let package = root.appendingPathComponent("Edited.gyrusimage")
try await tab.writeAsync(to: package)
check(!tab.hasChanges && !tab.needsImageSaveLocation, "Successful save updates clean state")
check(ImageDocumentIO.sameFile(ImageCompanions.package(for: sourceURL), package), "Reopening original locates companion")
check(try! Data(contentsOf: sourceURL) == source, "Save preserves original image bytes")
let stored = try ImageDocumentIO.readPackage(package)
let savedPDF = PDFDocument(data: stored.pdf)!
check(PDFDrawing.read(savedPDF.page(at: 0)!.annotations[0])?.text == "Editable note", "Package retains editable note")
check(stored.source == source, "Package embeds original image")

let png = root.appendingPathComponent("Export.png")
let pdf = root.appendingPathComponent("Export.pdf")
try await tab.exportImageAsync(to: png, asPDF: false)
try await tab.exportImageAsync(to: pdf, asPDF: true)
check(!tab.hasChanges && tab.recentFile.url == package, "Export does not change document identity or save state")
check(NSBitmapImageRep(data: try! Data(contentsOf: png))!.pixelsWide == 120, "PNG uses original width")
let exportedDocument = PDFDocument(url: pdf)!
let exportedPage = exportedDocument.page(at: 0)!
check(exportedPage.annotations.count == 1, "Export PDF retains editable annotations")
let nativePreview = NSBitmapImageRep(data: exportedPage.thumbnail(of: CGSize(width: 120, height: 80), for: .mediaBox).tiffRepresentation!)!
let notePixel = nativePreview.colorAt(x: nativePreview.pixelsWide / 2, y: nativePreview.pixelsHigh / 2)!.usingColorSpace(.deviceRGB)!
check(notePixel.redComponent > 0.7 && notePixel.greenComponent > 0.5 && notePixel.blueComponent < 0.7,
      "Exported note is visible in native PDF rendering, not only the Gyrus overlay")
tab.rotate(page: 0, by: 90)
try await tab.exportImageAsync(to: png, asPDF: false)
let rotatedPNG = NSBitmapImageRep(data: try Data(contentsOf: png))!
check(rotatedPNG.pixelsWide == 80 && rotatedPNG.pixelsHigh == 120, "Rotation swaps PNG dimensions")
check(rotatedPNG.colorAt(x: 2, y: 100)!.usingColorSpace(.deviceRGB)!.greenComponent > 0.7,
      "Rotated PNG moves pixels with the page rather than clipping the original")
check(rotatedPNG.colorAt(x: 77, y: 100)!.alphaComponent < 0.1, "Rotation preserves transparency")
check(tab.hasChanges, "Export does not mark rotated document saved")
try await tab.saveAsync()
check(!tab.hasChanges, "Subsequent Save updates companion")

// Move the package away from its source: it remains self-contained.
let portable = root.appendingPathComponent("Portable.gyrusimage")
try FileManager.default.copyItem(at: package, to: portable)
check(try! ImageDocumentIO.readPackage(portable).source == source, "Moved package is portable")
// A changed on-disk companion must not be overwritten silently.
try Data("corrupt".utf8).write(to: package.appendingPathComponent("annotations.pdf"))
tab.rotate(page: 0, by: 90)
do { try await tab.saveAsync(); fatalError("External edits must be detected") } catch { check(tab.hasChanges, "Failed save preserves edits") }
let bad = root.appendingPathComponent("Bad.png")
try Data("bad".utf8).write(to: bad)
do { _ = try ImageDocumentIO.decode(Data("bad".utf8), filename: "Bad.png"); fatalError("Reject corrupt image") } catch {}
for type in [UTType.jpeg, .tiff, .heic] {
    guard let data = encoded(type) else { print("SKIP: encoder unavailable for \(type.identifier)"); continue }
    let loaded = try ImageDocumentIO.decode(data, filename: "Image")
    check(PDFDocument(data: loaded.pdf)!.pageCount == 1, "Decode \(type.identifier)")
}
let oriented = try ImageDocumentIO.decode(encoded(.jpeg, orientation: 6)!, filename: "Rotated.jpg")
check(PDFDocument(data: oriented.pdf)!.page(at: 0)!.bounds(for: .mediaBox).width == 80, "Normalize EXIF orientation")
let multiple = try ImageDocumentIO.decode(encoded(.tiff, frames: 2)!, filename: "Multiple.tiff")
check(PDFDocument(data: multiple.pdf)!.pageCount == 1, "Use first frame only")

// Exercise asynchronous loading, source-change protection, and both kinds in the native workspace.
let workspaceTask = Task { @MainActor in
    do {
        let loaded = try await ImageDocumentIO.load(portable, companion: nil)
        check(loaded.image != nil && loaded.packageURL == portable, "Load portable package")
        try Data("changed original".utf8).write(to: sourceURL)
        let changed = try await ImageDocumentIO.load(sourceURL, companion: portable)
        check(changed.sourceChanged && changed.image?.source == source, "Source changes preserve saved annotated version")
        let pdfTab = OpenedDocument(recentFile: RecentDocument(url: pdf), document: PDFDocument(url: pdf)!,
                                     data: try Data(contentsOf: pdf), url: pdf)
        check(pdfTab.capabilities.sourceText && pdfTab.capabilities.paginated, "PDF capabilities remain enabled")
        let imageTab = OpenedDocument(recentFile: RecentDocument(url: portable), document: PDFDocument(data: loaded.data)!,
                                       data: loaded.data, url: portable, image: loaded.image, packageURL: portable)
        await pdfTab.waitForHistory()
        await imageTab.waitForHistory()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let defaults = UserDefaults(suiteName: "GyrusImageTests")!
        let sides = WorkspaceSidebarState()
        sides.layout.select(.outline)
        for scheme in [ColorScheme.light, .dark] {
            let view = ContentView.workspaceFixture(tabs: [imageTab, pdfTab], home: false, defaults: defaults, split: true, sidebars: sides)
            let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(500))
            @MainActor func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let canvases = descendants(host).compactMap { $0 as? PDFCanvas.DocumentView }
            let imageCanvas = canvases.first { $0.document === imageTab.document }!
            check(!imageCanvas.sourceTextEnabled && imageCanvas.displayMode == .singlePage, "Image canvas enforces single-page and source-text capabilities")
            check(abs(imageCanvas.scaleFactor - 1) < 0.01, "100% image zoom is one pixel per point")
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("mixed-\(scheme).png"))
        }
        window.orderOut(nil)
        defaults.removePersistentDomain(forName: "GyrusImageTests")
        print("PASS: image loading, EXIF orientation, frame limits, annotations, undo/redo, portable saves, export dimensions, source protection, and mixed workspace rendering")
    } catch { fatalError("Image regression failed: \(error)") }
}
await workspaceTask.value
