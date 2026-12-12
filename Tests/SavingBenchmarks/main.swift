import AppKit
import PDFKit

func elapsed(_ start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

func report(_ metric: String, _ samples: [Double]) {
    let ordered = samples.sorted()
    func percentile(_ fraction: Double) -> Double {
        ordered[max(0, Int(ceil(Double(ordered.count) * fraction)) - 1)]
    }
    var result: [String: Any] = ["metric": metric, "n": samples.count,
        "p50_ms": percentile(0.5), "min_ms": ordered.first!, "max_ms": ordered.last!]
    if samples.count >= 100 {
        result["p95_ms"] = percentile(0.95)
        result["p99_ms"] = percentile(0.99)
    }
    let json = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    print(String(decoding: json, as: UTF8.self))
}

let application = NSApplication.shared
let root = FileManager.default.temporaryDirectory.appendingPathComponent("gyrus-benchmark-" + UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }

for (name, pages, annotations) in [("small", 5, 0), ("dense", 158, 1000)] {
    let pdf = PDFDocument()
    for index in 0..<pages { pdf.insert(PDFPage(), at: index) }
    let first = pdf.page(at: 0)!
    for index in 0..<annotations {
        let bounds = CGRect(x: 10 + index % 20 * 20, y: 10 + index / 20 * 10, width: 10, height: 8)
        first.addAnnotation(PDFAnnotation(bounds: bounds, forType: .square, withProperties: nil))
    }
    let source = pdf.dataRepresentation()!
    let file = root.appendingPathComponent(name + ".pdf")
    try source.write(to: file)
    print("fixture=\(name) pages=\(pages) nativeAnnotations=\(annotations) bytes=\(source.count)")
    let store = RecoveryStore(root: root.appendingPathComponent(name))
    let tab = OpenedDocument(recentFile: RecentDocument(url: file), document: pdf, data: source, url: file, recoveryStore: store)
    await tab.waitForHistory()
    var completion: [Double] = [], durability: [Double] = [], undo: [Double] = [], saves: [Double] = []
    var drawing = PDFDrawing(kind: .note, style: .standard(for: .note),
                             points: [.init(x: 8, y: 8), .init(x: 120, y: 90)], text: "Benchmark")
    for index in 0..<110 {
        drawing.text = "Benchmark \(index)"
        let start = DispatchTime.now().uptimeNanoseconds
        precondition(tab.editDrawings(on: tab.document.page(at: 0)!, putting: [drawing]))
        let finished = elapsed(start)
        try await tab.flushHistory()
        if index >= 10 { completion.append(finished); durability.append(elapsed(start)) }
        let undoStart = DispatchTime.now().uptimeNanoseconds
        tab.undo()
        if index >= 10 { undo.append(elapsed(undoStart)) }
        tab.redo()
        try await tab.flushHistory()
    }
    for index in 0..<12 {
        tab.rotate(page: pages - 1, by: 90)
        let start = DispatchTime.now().uptimeNanoseconds
        try await tab.saveAsync()
        if index >= 2 { saves.append(elapsed(start)) }
        try await tab.flushHistory()
    }
    report(name + ".annotation", completion)
    report(name + ".durability", durability)
    report(name + ".undo", undo)
    report(name + ".save", saves)
    if name == "dense", ProcessInfo.processInfo.environment["GYRUS_BENCH_JUMPS"] == "1" {
        let tip = tab.historyCursor
        var jumps: [Double] = []
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            tab.restoreHistory(to: tip - 64)
            try await tab.flushHistory()
            precondition(tab.historyCursor == tip - 64)
            jumps.append(elapsed(start))
            tab.restoreHistory(to: tip)
            try await tab.flushHistory()
            precondition(tab.historyCursor == tip)
        }
        report("dense.history_jump_64", jumps)
    }
    try await tab.prepareToClose()
}

if let batches = Int(ProcessInfo.processInfo.environment["GYRUS_BENCH_BURST_BATCHES"] ?? ""), batches > 0 {
    let document = PDFDocument()
    document.insert(PDFPage(), at: 0)
    let source = document.dataRepresentation()!
    let recovery = root.appendingPathComponent("burst-recovery")
    let store = RecoveryStore(root: recovery)
    var documents: [OpenedDocument] = []
    for index in 0..<5 {
        let url = root.appendingPathComponent("burst-\(index).pdf")
        try source.write(to: url)
        let tab = OpenedDocument(recentFile: RecentDocument(url: url), document: PDFDocument(data: source)!,
                                 data: source, url: url, recoveryStore: store)
        await tab.waitForHistory()
        documents.append(tab)
    }
    var times: [Double] = []
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<batches {
        let batch = DispatchTime.now().uptimeNanoseconds
        for document in documents { for _ in 0..<40 { document.rotate(page: 0, by: 90) } }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for document in documents { group.addTask { try await document.flushHistory() } }
            try await group.waitForAll()
        }
        times.append(elapsed(batch))
    }
    let count = batches * documents.count * 40
    precondition(documents.allSatisfy { $0.recovery?.history.lastSequence == batches * 40 })
    print("burst_documents=\(documents.count) accepted_operations=\(count) elapsed_ms=\(elapsed(start)) recovery_bytes=\(store.diskUsage)")
    report("burst.drain_200_edits", times)
    for document in documents { try await document.prepareToClose() }
}
