import AppKit
import PDFKit

// Arguments: PDF fixture path (or '-' for synthetic pages), pages, annotations per page,
// transaction count, simultaneous documents, and operation (rotation, drawing, comment, mixed).
// Use real PDFs for size-specific benchmarks.
let args = CommandLine.arguments
let fixture = args.count > 1 ? args[1] : "-"
let pageCount = args.count > 2 ? Int(args[2]) ?? 10 : 10
let density = args.count > 3 ? Int(args[3]) ?? 10 : 10
let edits = args.count > 4 ? Int(args[4]) ?? 100 : 100
let count = args.count > 5 ? Int(args[5]) ?? 1 : 1
let operation = args.count > 6 ? args[6] : "rotation"
precondition(pageCount > 0 && density >= 0 && edits > 0 && count > 0)
let app = NSApplication.shared
let bytes: Data
if fixture == "-" {
    let synthetic = PDFDocument()
    for index in 0..<pageCount {
        let page = PDFPage()
        for item in 0..<density {
            let annotation = PDFAnnotation(bounds: CGRect(x: item % 20 * 10, y: item / 20 * 10, width: 8, height: 8), forType: .square, withProperties: nil)
            page.addAnnotation(annotation)
        }
        synthetic.insert(page, at: index)
    }
    bytes = synthetic.dataRepresentation()!
} else { bytes = try Data(contentsOf: URL(fileURLWithPath: fixture)) }
let tabs = (0..<count).map { index in
    let url = URL(fileURLWithPath: "/tmp/gyrus-benchmark-\(index).pdf")
    let tab = OpenedDocument(recentFile: RecentDocument(url: url), document: PDFDocument(data: bytes)!, data: bytes, url: url)
    tab.confirmTruncation = { true }
    return tab
}
let clock = ContinuousClock()
var commits: [Double] = []
var undos: [Double] = []
func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}
func percentile(_ values: [Double]) -> Double { values.sorted()[max(0, Int(Double(values.count) * 0.95) - 1)] }
for tab in tabs {
    for index in 0..<edits {
        let start = clock.now
        let pageIndex = index % tab.document.pageCount
        let page = tab.document.page(at: pageIndex)!
        let selected = operation == "mixed" ? ["rotation", "drawing", "comment"][index % 3] : operation
        switch selected {
        case "drawing":
            let drawing = PDFDrawing(kind: .rectangle, style: .standard(for: .rectangle), points: [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 30)])
            precondition(tab.editDrawings(on: page, putting: [drawing]), "Drawing transaction failed")
        case "comment":
            precondition(tab.addPageComment("Benchmark comment \(index)", to: .point(page, CGRect(x: 20, y: 20, width: 12, height: 12))) != nil, "Comment transaction failed")
        default: tab.rotate(page: pageIndex, by: 90)
        }
        precondition(tab.history.cursor == index + 1, "History commit did not advance")
        commits.append(milliseconds(start.duration(to: clock.now)))
    }
    for _ in 0..<min(100, edits) {
        let start = clock.now
        tab.undo()
        undos.append(milliseconds(start.duration(to: clock.now)))
    }
    for _ in 0..<min(100, edits) { tab.redo() }
    for distance in [10, 100, 1000, 10000] where distance <= edits {
        let target = tab.history.revision(at: tab.history.cursor - distance)
        let start = clock.now
        tab.restoreRevision(target)
        print("Jump \(distance): \(milliseconds(start.duration(to: clock.now))) ms")
        tab.restoreRevision(tab.history.entries.last!.revisionID)
    }
}
DocumentSessions.shared.sampleProcessMemory()
print("PDF bytes: \(bytes.count), documents: \(count), pages: \(tabs[0].document.pageCount), annotations/page: \(density)")
print("Commit p95: \(percentile(commits)) ms, undo p95: \(percentile(undos)) ms")
print("Retained History bytes: \(tabs.reduce(0) { $0 + $1.history.retainedBytes })")
print("Pending estimate: \(DocumentSessions.shared.maximumPendingBytes), execution estimate: \(DocumentSessions.shared.maximumExecutionBytes), peak resident bytes: \(DocumentSessions.shared.peakProcessBytes)")
let destination = FileManager.default.temporaryDirectory.appendingPathComponent("gyrus-history-benchmark-\(UUID().uuidString).pdf")
defer { try? FileManager.default.removeItem(at: destination) }
let saveStart = clock.now
try tabs[0].write(to: destination)
print("Save As: \(milliseconds(saveStart.duration(to: clock.now))) ms")
