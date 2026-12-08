import AppKit
import PDFKit
import SwiftUI

func check(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fatalError(message) }
}
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
let app = NSApplication.shared
setbuf(stdout, nil)
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let suite = "WorkspaceAppearanceRegression-" + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let image = NSImage(size: CGSize(width: 600, height: 800))
image.lockFocus()
NSColor.white.setFill()
NSBezierPath(rect: CGRect(x: 0, y: 0, width: 600, height: 800)).fill()
("Differential kinematics" as NSString).draw(at: CGPoint(x: 50, y: 700),
    withAttributes: [.font: NSFont.systemFont(ofSize: 24, weight: .semibold), .foregroundColor: NSColor.black])
("Read, annotate, and organize your documents.\n\nThe document stays crisp while the workspace changes appearance." as NSString)
    .draw(in: CGRect(x: 50, y: 480, width: 500, height: 160),
          withAttributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.black])
image.unlockFocus()
let document = PDFDocument()
for index in 0..<4 { document.insert(PDFPage(image: image)!, at: index) }
let outline = PDFOutline()
for (index, label) in ["Foundations", "Joint velocities", "Geometric Jacobian"].enumerated() {
    let item = PDFOutline()
    item.label = label
    item.destination = PDFDestination(page: document.page(at: index)!, at: CGPoint(x: 0, y: 800))
    outline.insertChild(item, at: index)
}
document.outlineRoot = outline
let url = output.appendingPathComponent("Kinematics.pdf")
var reading = PDFReadingState()
reading.sidebar.select(.outline)
let tab = OpenedPDF(recentFile: RecentPDF(url: url), document: document,
                    data: document.dataRepresentation()!, url: url, readingState: reading)
let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 820),
                      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
func render<V: View>(_ content: V, size: CGSize, name: String) throws -> NSHostingView<V> {
    let host = NSHostingView(rootView: content)
    host.frame = CGRect(origin: .zero, size: size)
    window.setContentSize(size)
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name + ".png"))
    return host
}
func click(_ point: CGPoint, in host: NSView) {
    let location = host.convert(point, to: nil)
    let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
    let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: 0.1,
                                windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!
    app.postEvent(up, atStart: true)
    app.sendEvent(down)
    if let event = app.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { app.sendEvent(event) }
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
}
func drag(from start: CGPoint, to end: CGPoint, in host: NSView) {
    func event(_ type: NSEvent.EventType, point: CGPoint, time: TimeInterval) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
            timestamp: time, windowNumber: window.windowNumber, context: nil,
            eventNumber: Int(time * 1000), clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
    }
    for step in 1...8 {
        let progress = CGFloat(step) / 8
        let point = CGPoint(x: start.x + (end.x - start.x) * progress,
                            y: start.y + (end.y - start.y) * progress)
        let moved = event(.leftMouseDragged, point: point, time: Double(step) * 0.03)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * 0.03) { app.postEvent(moved, atStart: false) }
    }
    let up = event(.leftMouseUp, point: end, time: 0.3)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { app.postEvent(up, atStart: false) }
    app.sendEvent(event(.leftMouseDown, point: start, time: 0))
    let deadline = Date().addingTimeInterval(0.7)
    while Date() < deadline {
        if let next = app.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                    until: Date().addingTimeInterval(0.03), inMode: .default, dequeue: true) {
            app.sendEvent(next)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
}
func contrast(_ foreground: Color, _ background: Color) -> Double {
    func luminance(_ color: Color) -> Double {
        let rgb = NSColor(color).usingColorSpace(.sRGB)!
        let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
            let value = Double($0)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return components[0] * 0.2126 + components[1] * 0.7152 + components[2] * 0.0722
    }
    let a = luminance(foreground), b = luminance(background)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}
for dark in [true, false] {
    let colors = WorkspaceColors(dark: dark)
    check(contrast(colors.text, colors.panel) >= 4.5, "Primary text contrast")
    check(contrast(colors.secondary, colors.panel) >= 4.5, "Secondary text contrast")
    check(contrast(colors.accent, colors.field) >= 3, "Focus indicator contrast")
}
print("PASS: light/dark palette text and focus contrast")
let homeFiles: [RecentPDF] = try (1...30).map { index in
    let file = output.appendingPathComponent(index == 1 ? "A long document filename for reviewing responsive thumbnail layouts.pdf" : "Document \(index).pdf")
    if index < 30 { try document.dataRepresentation()!.write(to: file) }
    return RecentPDF(url: file)
}
try MainActor.assumeIsolated {
    for scheme: ColorScheme in [.dark, .light] {
        for size in [CGSize(width: 960, height: 600), CGSize(width: 1280, height: 820), CGSize(width: 1600, height: 1000)] {
            let root = ContentView.workspaceFixture(tabs: [tab], home: false, defaults: defaults)
                .defaultAppStorage(defaults).environment(\.colorScheme, scheme)
            let host = try render(root, size: size, name: "workspace-\(scheme)-\(Int(size.width))")
            let pdf = descendants(host).compactMap { $0 as? PDFView }.first!
            check(pdf.backgroundColor == WorkspaceColors(dark: scheme == .dark).canvas, "Native canvas must follow workspace palette")
            check(tab.annotationRevision == 0 && !tab.hasChanges, "Appearance must not edit the document")
        }
        _ = try render(ContentView.workspaceFixture(tabs: [tab], home: true, defaults: defaults)
            .defaultAppStorage(defaults).environment(\.colorScheme, scheme),
                       size: CGSize(width: 1280, height: 820), name: "home-\(scheme)")
    }
    for scheme: ColorScheme in [.dark, .light] {
        let colors = WorkspaceColors(dark: scheme == .dark)
        check(contrast(scheme == .dark ? colors.shell : .white, colors.accent) >= 4.5, "Home primary action contrast")
        for size in [CGSize(width: 960, height: 600), CGSize(width: 1280, height: 820), CGSize(width: 1600, height: 1000)] {
            for count in [0, 1, 5, 6, 30] {
                _ = try render(HomeView(recentFiles: Array(homeFiles.prefix(count)), openFile: {}, openRecent: { _ in })
                    .modifier(WorkspaceScope(enabled: true)).environment(\.colorScheme, scheme),
                               size: size, name: "home-\(scheme)-\(Int(size.width))-\(count)")
            }
        }
        _ = try render(HomeConverter.fixture(source: .pdf, input: homeFiles[0].url)
            .modifier(WorkspacePanel()).modifier(WorkspaceScope(enabled: true)).environment(\.colorScheme, scheme),
                       size: CGSize(width: 960, height: 120), name: "converter-selected-\(scheme)")
    }
    var homeOpenCount = 0
    var openedRecent: RecentPDF?
    let homeHost = try render(HomeView(recentFiles: [homeFiles[29]], openFile: { homeOpenCount += 1 },
                                      openRecent: { openedRecent = $0 })
        .modifier(WorkspaceScope(enabled: true)).environment(\.colorScheme, .dark),
                             size: CGSize(width: 960, height: 600), name: "home-unavailable-preview")
    click(CGPoint(x: 65, y: 24), in: homeHost)
    check(homeOpenCount == 1, "Open File action")
    click(CGPoint(x: 110, y: 170), in: homeHost)
    check(openedRecent == homeFiles[29], "Unavailable previews must retain their recent-file opening action")
    let png = output.appendingPathComponent("conversion-input.png")
    let conversionBitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
    try conversionBitmap.representation(using: .png, properties: [:])!.write(to: png)
    let converted = try DocumentConversion.convert(png, from: .png, to: .pdf)
    check(PDFDocument(data: converted)?.pageCount == 1, "Image conversion must still produce a PDF")
    do {
        _ = try DocumentConversion.convert(output.appendingPathComponent("missing.png"), from: .png, to: .pdf)
        fatalError("Missing input must report a conversion error")
    } catch { }
    check(ConversionFormat.pdf.outputs == [.text, .tiff] && ConversionFormat.docx.outputs == [.pdf], "Conversion format combinations")
    print("PASS: Home grid matrix, primary action contrast, unavailable preview/open callbacks, converter selection, output and failure")
    let longTabs = ["Differential-Kinematics-Revision.pdf", "Direct-Kinematics-Revision.pdf"].map { name in
        let file = output.appendingPathComponent(name)
        return OpenedPDF(recentFile: RecentPDF(url: file), document: document,
                         data: document.dataRepresentation()!, url: file, readingState: reading)
    }
    for scheme: ColorScheme in [.dark, .light] {
        _ = try render(ContentView.workspaceFixture(tabs: longTabs, home: false, defaults: defaults)
            .defaultAppStorage(defaults).environment(\.colorScheme, scheme),
                       size: CGSize(width: 1280, height: 820), name: "document-tabs-\(scheme)")
    }
    let tabProbe = TabSlideProbe(tabs: longTabs)
    let slidingHost = try render(TabSlideHarness(probe: tabProbe)
        .modifier(WorkspaceScope(enabled: true)).environment(\.colorScheme, .dark),
                                size: CGSize(width: 960, height: 40), name: "sliding-tabs-before")
    drag(from: CGPoint(x: 100, y: 20), to: CGPoint(x: 590, y: 20), in: slidingHost)
    check(tabProbe.tabs.map(\.id) == longTabs.reversed().map(\.id), "A real tab drag must retain the new order after release")
    check(tabProbe.selectedID == longTabs[0].id, "Dragging must retain the held document selection")
    drag(from: CGPoint(x: 450, y: 20), to: CGPoint(x: 35, y: 20), in: slidingHost)
    check(tabProbe.tabs.map(\.id) == longTabs.map(\.id), "A real reverse drag must slide the tab back")
    click(CGPoint(x: 400, y: 20), in: slidingHost)
    check(tabProbe.selectedID == longTabs[1].id, "Ordinary tab clicks must still select documents")
    print("PASS: native mouse drags slide tabs in both directions and retain order on release")
    let ordered = DocumentTabOrdering.reordered(longTabs, moving: longTabs[0].id,
                                                relativeTo: longTabs[1].id, after: true)
    check(ordered.map(\.id) == longTabs.reversed().map(\.id), "Move a tab after its neighbor")
    check(DocumentTabOrdering.reordered(ordered, moving: longTabs[0].id,
        relativeTo: longTabs[1].id, after: false).map(\.id) == longTabs.map(\.id), "Move a tab before its neighbor")
    check(DocumentTabOrdering.reordered(longTabs, moving: UUID(),
        relativeTo: longTabs[0].id, after: true).map(\.id) == longTabs.map(\.id), "Ignore unknown dragged documents")
    tab.readingState.sidebar.select(.thumbnails)
    let reader = try render(ContentView.workspaceFixture(tabs: [tab], home: false, defaults: defaults)
        .defaultAppStorage(defaults).environment(\.colorScheme, .dark),
                            size: CGSize(width: 960, height: 600), name: "clickable-thumbnails")
    click(CGPoint(x: 180, y: 310), in: reader)
    check(tab.readingState.page == 2, "Clicking the second thumbnail must navigate to page 2")
    let zoomView = descendants(reader).compactMap { $0 as? PDFCanvas.DocumentView }.first!
    let center = CGPoint(x: zoomView.bounds.midX, y: zoomView.bounds.midY)
    zoomView.magnify(by: 0.2, at: center)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    check(tab.readingState.zoomPercent == 120, "Pinching out must synchronize the zoom percentage")
    let scale = zoomView.scaleFactor
    zoomView.updateScale()
    check(abs(zoomView.scaleFactor - scale) < 0.001, "Layout must retain pinch zoom")
    zoomView.magnify(by: -0.25, at: center)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    check(tab.readingState.zoomPercent == 90, "Pinching in must reduce the zoom percentage")
    zoomView.magnify(by: 100, at: center)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    check(tab.readingState.zoomPercent == 400, "Pinch zoom upper limit")
    zoomView.magnify(by: -1, at: center)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    check(tab.readingState.zoomPercent == 50, "Pinch zoom lower limit")
    tab.readingState.zoomPercent = 100
    tab.readingState.sidebar.select(.outline)
    print("PASS: thumbnail clicks, pinch zoom state and bounds, bidirectional tab ordering")
    let annotated = try render(ContentView.workspaceFixture(tabs: [tab], home: false, defaults: defaults)
        .defaultAppStorage(defaults).environment(\.colorScheme, .dark),
                               size: CGSize(width: 960, height: 600), name: "before-annotation")
    click(CGPoint(x: 23, y: 288), in: annotated)
    check(descendants(annotated).contains { $0 is PDFDrawingInspectorHostingView }, "Annotation rail button must open its inspector")
    tab.readingState.showsSearch = true
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    check(descendants(annotated).contains { $0 is PDFDrawingInspectorHostingView }, "Opening search must retain annotation mode")
    let bitmap = annotated.bitmapImageRepForCachingDisplay(in: annotated.bounds)!
    annotated.cacheDisplay(in: annotated.bounds, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("annotation-with-search.png"))
    tab.readingState.showsSearch = false
    print("PASS: workspace size/appearance matrix, native PDF background, Home fixtures, unchanged document, annotation with search")
    var note = PDFDrawing(kind: .note, style: .standard(for: .note),
                          points: [CGPoint(x: 0, y: 0), CGPoint(x: 300, y: 300)])
    note.text = "Keep this selected text"
    let session = PDFDrawingSession()
    session.textEdit = .init(page: document.page(at: 0)!, drawing: note, isNew: false)
    session.textDraft = note.text
    var finished = false
    let host = try render(EditorHarness(session: session, finish: { finished = true })
        .modifier(WorkspaceScope(enabled: true)).environment(\.colorScheme, .dark),
                          size: CGSize(width: 880, height: 600), name: "editor")
    let input = descendants(host).compactMap { $0 as? NSTextView }.first!
    input.setSelectedRange(NSRange(location: 2, length: 6))
    let selection = input.selectedRange()
    // Real font-size button click, allowing click-away work to run before release.
    let point = host.convert(CGPoint(x: 29, y: 282), to: nil)
    let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
    let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0.1,
                                windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { app.postEvent(up, atStart: true) }
    app.sendEvent(down)
    if let event = app.nextEvent(matching: .leftMouseUp, until: Date().addingTimeInterval(0.2), inMode: .default, dequeue: true) {
        app.sendEvent(event)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    check(!finished && session.textEdit != nil, "Inspector interaction must retain editing")
    check(session.textEdit!.drawing.resolvedTextStyle.fontSize == 12, "Font button must apply formatting")
    check(input.selectedRange() == selection && input.string == note.text, "Formatting must preserve selected text")
    print("PASS: themed native inspector applies formatting without losing editing or selection")
}
window.orderOut(nil)
print("Artifacts: \(output.path)")

struct EditorHarness: View {
    let session: PDFDrawingSession
    let finish: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            PDFDrawingInspectorHost(content: PDFDrawingInspector(kind: .note,
                style: session.textEdit!.drawing.resolvedTextStyle, canArrange: false,
                changeStyle: session.updateNoteTextStyle, arrange: { _ in }, duplicate: {}, delete: {},
                noteLink: nil, changeNoteLink: { _ in }, isEditingNoteText: true))
                .frame(width: 280, height: 600)
                .modifier(WorkspacePanel())
            PDFDrawingTextEditor(edit: session.textEdit!, frame: CGRect(x: 40, y: 40, width: 300, height: 300),
                scale: 1, cancel: finish, save: { _ in finish() },
                text: Binding(get: { session.textDraft }, set: { session.textDraft = $0 }))
                .frame(width: 600, height: 600)
        }
    }
}

@Observable final class TabSlideProbe {
    var tabs: [OpenedPDF]
    var selectedID: UUID?
    init(tabs: [OpenedPDF]) { self.tabs = tabs; selectedID = tabs.first?.id }
}
struct TabSlideHarness: View {
    let probe: TabSlideProbe
    var body: some View {
        DocumentTabBar(tabs: probe.tabs, selectedID: probe.selectedID,
            select: { probe.selectedID = $0.id }, close: { tab in probe.tabs.removeAll { $0.id == tab.id } },
            reorder: { id, target, after in
                probe.tabs = DocumentTabOrdering.reordered(probe.tabs, moving: id, relativeTo: target, after: after)
            })
    }
}
