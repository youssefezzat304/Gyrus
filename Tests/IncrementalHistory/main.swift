import AppKit
import PDFKit
import Foundation
import Darwin
import SQLite3

// Run only on explicit request. No windows, screenshots, sleeps, or visual comparisons.
nonisolated final class WriterGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var used = false
    private let stage: String
    init(stage: String = "beforeTransaction") { self.stage = stage }
    func intercept(_ stage: String) {
        guard stage == self.stage else { return }
        lock.lock(); let first = !used; used = true; lock.unlock()
        if first { entered.signal(); release.wait() }
    }
}
// A child exits at a named transaction boundary; the parent verifies restart semantics.
if CommandLine.arguments.count == 5 && CommandLine.arguments[1] == "--journal-interrupt" {
    let root = URL(fileURLWithPath: CommandLine.arguments[2])
    let id = UUID(uuidString: CommandLine.arguments[3])!
    let stage = CommandLine.arguments[4]
    var record = try RecoveryStore(root: root).record(id)!
    record.history.entries.append(HistoryAction(title: "Rotation", page: 1, date: Date(timeIntervalSince1970: 0),
        operation: HistoryOperation(rotations: [.init(page: 0, before: 0, after: 90)]), resultDigest: "after-crash"))
    record.history.cursor += 1
    record.journalRevision = (record.journalRevision ?? 0) + 1
    try JournalDatabase(root: root, fault: { if $0 == stage { kill(getpid(), SIGKILL) } }).store(record, destructive: false)
    fatalError("Crash boundary was not reached")
}
if CommandLine.arguments.count == 5 && CommandLine.arguments[1] == "--save-interrupt" {
    let application = NSApplication.shared
    let root = URL(fileURLWithPath: CommandLine.arguments[2])
    let id = UUID(uuidString: CommandLine.arguments[3])!
    let stage = CommandLine.arguments[4]
    let record = try RecoveryStore(root: root).record(id)!
    let file = record.file.url
    let request = SaveRequest(session: id, generation: UUID(), history: record.history,
        state: DocumentStateID(rawValue: record.history.currentDigest!), revision: record.journalRevision ?? 0, comments: CommentState(comments: [], draft: nil),
        commentRevision: 0, destination: file, expectedData: try Data(contentsOf: file), selectedVersion: nil,
        image: nil, emergencyPDF: nil)
    _ = try await SaveService(root: root, fault: { if $0 == stage { kill(getpid(), SIGKILL) } }).write(request)
    fatalError("Save crash boundary was not reached")
}
nonisolated final class ManualActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0
    private var sleepers: [(UInt64, CheckedContinuation<Void, Never>)] = []
    private var registrations: [(Int, CheckedContinuation<Void, Never>)] = []
    func now() -> UInt64 { lock.lock(); defer { lock.unlock() }; return current }
    func sleep(_ duration: UInt64) async {
        await withCheckedContinuation { continuation in
            lock.lock(); sleepers.append((current + duration, continuation))
            let ready = registrations.filter { $0.0 <= sleepers.count }
            registrations.removeAll { $0.0 <= sleepers.count }; lock.unlock()
            ready.forEach { $0.1.resume() }
        }
    }
    func waitForSleepers(_ count: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if sleepers.count >= count { lock.unlock(); continuation.resume() }
            else { registrations.append((count, continuation)); lock.unlock() }
        }
    }
    func advance(to next: UInt64) {
        lock.lock(); current = next
        let ready = sleepers.filter { $0.0 <= next }
        sleepers.removeAll { $0.0 <= next }; lock.unlock()
        ready.forEach { $0.1.resume() }
    }
}
nonisolated final class MainThreadWork: @unchecked Sendable {
    private let lock = NSLock()
    private var violations: [String] = []
    func record(_ event: String, _ main: Bool) {
        if main && ["PDFSerialization", "PDFMaterialization", "PDFHash", "JournalCommit"].contains(event) {
            lock.lock(); violations.append(event); lock.unlock()
        }
    }
    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return violations.isEmpty }
}
let application = NSApplication.shared
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let store = RecoveryStore(root: root)
let document = PDFDocument()
for _ in 0..<158 { document.insert(PDFPage(), at: document.pageCount) }
let original = document.dataRepresentation()!
let file = root.appendingPathComponent("Large.pdf")
try original.write(to: file)
let gate = WriterGate()
let journal = HistoryJournal(root: root, fault: gate.intercept)
let tab = OpenedDocument(recentFile: RecentDocument(url: file), document: document,
    data: original, url: file, recoveryStore: store, historyJournal: journal)
await tab.waitForHistory()
let mainWork = MainThreadWork()
HistoryInstrumentation.observe(mainWork.record)
tab.rotate(page: 0, by: 90)
// UI mutation has already finished, before any journal acknowledgement.
precondition(document.page(at: 0)!.rotation == 90 && tab.historyEntries.count == 1)
await Task.detached { gate.entered.wait() }.value
tab.rotate(page: 1, by: 180)
precondition(document.page(at: 1)!.rotation == 180 && tab.historyEntries.count == 2)
precondition(tab.historyEntries.allSatisfy { $0.delta == nil && $0.operation != nil })
precondition(mainWork.isEmpty, "Annotation completion must not serialize, hash, replay, or commit on the main thread")
HistoryInstrumentation.observe(nil)
let cancelledFlush = Task { @MainActor in try await tab.prepareToClose() }
cancelledFlush.cancel()
gate.release.signal()
try await tab.flushHistory()
do { try await cancelledFlush.value; fatalError("A cancelled close must stay open") }
catch is CancellationError {}
precondition(tab.hasChanges && tab.historyEntries.count == 2)
let recordID = tab.recovery!.id
let stored = try await Task.detached { try store.record(recordID) }.value!
precondition(stored.version == 3 && stored.history.entries.count == 2)
tab.undo()
precondition(document.page(at: 1)!.rotation == 0 && tab.canRedo)
tab.redo()
precondition(document.page(at: 1)!.rotation == 180)
try await tab.saveAsync()
precondition(!tab.hasChanges && tab.canUndo)
let note = PDFDrawing(kind: .note, style: .standard(for: .note), points: [CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 90)], text: "Durable")
precondition(tab.editDrawings(on: document.page(at: 0)!, putting: [note]))
let count = tab.historyEntries.count
tab.undo()
precondition(tab.document.page(at: 0)!.annotations.compactMap(PDFDrawing.read).isEmpty)
precondition(!tab.editDrawings(on: document.page(at: 0)!, putting: [note]))
precondition(tab.showsHistoryBranchWarning && tab.historyEntries.count == count)
tab.cancelHistoryBranchEdit()
precondition(tab.canRedo)
precondition(!tab.editDrawings(on: document.page(at: 0)!, putting: [note]))
tab.proceedWithHistoryBranchEdit()
try await tab.flushHistory()
precondition(!tab.canRedo && !tab.showsHistoryBranchWarning)
let state = tab.document.page(at: 0)!.annotations.compactMap(PDFDrawing.read)
tab.clearHistory()
try await tab.flushHistory()
precondition(tab.historyEntries.isEmpty && !tab.canUndo && !tab.canRedo)
precondition(tab.document.page(at: 0)!.annotations.compactMap(PDFDrawing.read) == state)
let summary = try await Task.detached { try store.records(metadataOnly: true) }.value.first { $0.id == recordID }!
precondition(summary.history.baseline.isEmpty && summary.history.entries.isEmpty)
// Legacy conversion retains the cursor and saved position and supports native undo.
let legacyDoc = PDFDocument(); legacyDoc.insert(PDFPage(), at: 0)
let baseline = legacyDoc.dataRepresentation()!
legacyDoc.page(at: 0)!.rotation = 90
let after = legacyDoc.dataRepresentation()!
var legacy = DocumentHistory(baseline: baseline, savedDigest: ImageDocumentIO.digest(baseline))
try legacy.record(after, title: "Rotate page", page: 1, limit: 100)
legacy.savedDigest = legacy.entries[0].resultDigest!
let converted = try await Task.detached { [legacy] in try HistoryCodec.migrate(legacy) }.value
precondition(converted.cursor == 1 && converted.savedPosition == 1)
precondition(converted.entries[0].id == legacy.entries[0].id && converted.entries[0].operation != nil)
let rendered = try await journal.materialize(converted)
precondition(PDFDocument(data: rendered)!.page(at: 0)!.rotation == 90)
print("PASS: blocked writer, immediate mutation, operation persistence, undo/redo, save, branch confirmation, clear, metadata discovery, legacy conversion")

// Activity lifetimes use a manual clock, rather than elapsed-time assertions or sleeps.
let clock = ManualActivityClock()
let activities = BackgroundActivityRegistry(now: clock.now, sleep: clock.sleep)
let selected = UUID(), other = UUID()
let saving = activities.begin("Saving history", document: selected)
let blocking = activities.begin("Updating history", document: other, blocksEditing: true)
precondition(activities.activity(for: selected)?.label == "Updating history")
precondition(activities.blocksEditing(other))
let blockingHidden = activities.end(blocking)!
precondition(!activities.blocksEditing(other), "Minimum spinner lifetime must never extend editing restrictions")
// Wait for timer registration, then advance the injected clock.
await clock.waitForSleepers(1)
clock.advance(to: 150_000_000)
await blockingHidden.value
precondition(activities.activity(for: selected)?.label == "Saving history")
await activities.end(saving)?.value
precondition(activities.activity(for: selected) == nil)

// Native annotation payloads retain drawing identity, order, and independent comments.
let operationDoc = PDFDocument(); operationDoc.insert(PDFPage(), at: 0)
let operationPage = operationDoc.page(at: 0)!
let signature = PDFDrawing(kind: .signature, style: .standard(for: .signature),
    points: [CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 20)], signaturePNG: Data([1, 2, 3]))
let drawingOperation = HistoryOperation(changes: [.init(page: 0, id: "drawing-" + signature.id.uuidString,
    before: nil, after: .drawing(signature), beforeIndex: nil, afterIndex: 0)])
let nativeComment = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 20, height: 20), forType: .text, withProperties: nil)
nativeComment.contents = "Independent"
operationPage.addAnnotation(nativeComment)
try drawingOperation.apply(to: operationDoc, source: operationDoc)
precondition(operationPage.annotations.compactMap(PDFDrawing.read).first?.id == signature.id)
try drawingOperation.apply(to: operationDoc, source: operationDoc, reverse: true)
// PDFKit may materialize the text note's native popup when the page is edited.
precondition(operationPage.annotations.filter { $0.type != "Popup" } == [nativeComment])

// Checkpoints and bounded retention replay the same state, including the redo side of the cursor.
var bounded = DocumentHistory(baseline: original, savedDigest: "start", baselineDigest: "start")
for index in 0..<80 {
    bounded.entries.append(HistoryAction(title: "Rotation", page: 1, date: Date(timeIntervalSince1970: 0),
        operation: HistoryOperation(rotations: [.init(page: 0, before: index % 4 * 90, after: (index + 1) % 4 * 90)]), resultDigest: "state-\(index)"))
    bounded.cursor += 1
    try bounded.trim(64)
}
precondition(bounded.entries.count == 64 && bounded.retired?.count == 16)
let tipBytes = try await journal.materialize(bounded)
bounded.checkpointData = tipBytes; bounded.checkpointState = bounded.currentDigest
bounded.cursor -= 1
let beforeTip = try await journal.materialize(bounded)
precondition(PDFDocument(data: beforeTip)!.page(at: 0)!.rotation == 270)
bounded.cursor += 1
let boundedTip = try await journal.materialize(bounded)
precondition(PDFDocument(data: boundedTip)!.page(at: 0)!.rotation == 0)

let crashTrials = max(1, Int(ProcessInfo.processInfo.environment["GYRUS_CRASH_TRIALS"] ?? "1") ?? 1)
for boundary in ["afterArtifactPublication", "beforeCommit", "afterCommit"] {
  for index in 0..<crashTrials {
    let crashRoot = root.appendingPathComponent("\(boundary)-\(index)")
    let crashJournal = HistoryJournal(root: crashRoot)
    var base = RecoveryRecord(version: 2, file: RecentDocument(url: file),
        history: DocumentHistory(baseline: original, savedDigest: "start", baselineDigest: "start"), readingState: PDFReadingState())
    base.journalRevision = 1
    try await crashJournal.save(base)
    await crashJournal.close(base.id)
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--journal-interrupt", crashRoot.path, base.id.uuidString, boundary]
    try child.run()
    await Task.detached { child.waitUntilExit() }.value
    precondition(child.terminationReason == .uncaughtSignal)
    let restarted = try await Task.detached { [base] in try RecoveryStore(root: crashRoot).record(base.id) }.value!
    precondition(restarted.history.entries.count == (boundary == "afterCommit" ? 1 : 0))
    let restartBytes = try await crashJournal.materialize(restarted.history)
    precondition(PDFDocument(data: restartBytes)!.page(at: 0)!.rotation == (boundary == "afterCommit" ? 90 : 0))
  }
}
// Failed commits preserve the last durable state and remain retryable.
let failing = HistoryJournal(root: root, fault: { stage in
    if stage == "beforeCommit" { throw HistoryFailure.storage("Injected full disk") }
})
var failed = stored
failed.journalRevision = 100_000
failed.history.cursor = 0
let beforeFailure = try await Task.detached { try store.record(recordID) }.value!
do { try await failing.save(failed); fatalError("Injected commit failure must throw") } catch {}
let afterFailure = try await Task.detached { try store.record(recordID) }.value!
precondition(afterFailure.journalRevision == beforeFailure.journalRevision && afterFailure.history.cursor == beforeFailure.history.cursor)
print("PASS: deterministic activity timing, annotation identity, independent comments, retained floor/checkpoint replay, killed transactions, rollback on failure")

// Backpressure preserves every queued edit and stops additional mutations at the bound.
let backlogRoot = root.appendingPathComponent("Backpressure")
let backlogGate = WriterGate()
let backlog = OpenedDocument(recentFile: RecentDocument(url: file), document: PDFDocument(data: original)!,
    data: original, url: file, recoveryStore: RecoveryStore(root: backlogRoot),
    historyJournal: HistoryJournal(root: backlogRoot, fault: backlogGate.intercept))
await backlog.waitForHistory()
backlog.rotate(page: 0, by: 90)
await Task.detached { backlogGate.entered.wait() }.value
for _ in 1..<1024 { backlog.rotate(page: 0, by: 90) }
precondition(backlog.editingBlocked && !backlog.canAnnotate)
let backlogState = backlog.recovery!.history.currentDigest
backlog.rotate(page: 0, by: 90)
precondition(backlog.recovery!.history.currentDigest == backlogState)
backlogGate.release.signal()
try await backlog.flushHistory()
precondition(!backlog.editingBlocked && backlog.canAnnotate)
let backlogSnapshot = backlog.recovery!
let backlogStored = try await Task.detached { try RecoveryStore(root: backlogRoot).record(backlogSnapshot.id) }.value!
precondition(backlogStored.history.lastSequence == 1024)
let backlogReplay = try await HistoryJournal(root: backlogRoot).materialize(backlogStored.history)
precondition(PDFDocument(data: backlogReplay)!.page(at: 0)!.rotation == 0)

// A Save captures one annotation state while new edits and comment autosave continue.
let raceRoot = root.appendingPathComponent("SaveRace")
let raceFile = root.appendingPathComponent("SaveRace.pdf")
try original.write(to: raceFile)
let saveGate = WriterGate(stage: "beforeSourceWrite")
let racing = OpenedDocument(recentFile: RecentDocument(url: raceFile), document: PDFDocument(data: original)!,
    data: original, url: raceFile, recoveryStore: RecoveryStore(root: raceRoot),
    historyJournal: HistoryJournal(root: raceRoot, fault: saveGate.intercept))
await racing.waitForHistory()
racing.rotate(page: 0, by: 90)
let savingTask = Task { @MainActor in try await racing.saveAsync() }
await Task.detached { saveGate.entered.wait() }.value
racing.rotate(page: 0, by: 90)
let raceComment = racing.addPageComment("During Save", to: .point(racing.document.page(at: 0)!, CGRect(x: 4, y: 4, width: 16, height: 16)))!
try await racing.flushCommentsAsync()
precondition(PDFDocument(url: raceFile)!.page(at: 0)!.rotation == 0)
saveGate.release.signal()
try await savingTask.value
precondition(racing.hasChanges && racing.document.page(at: 0)!.rotation == 180)
let raceSaved = PDFDocument(url: raceFile)!
precondition(raceSaved.page(at: 0)!.rotation == 90 && !raceSaved.page(at: 0)!.annotations.contains { $0.contents == "During Save" })
precondition(racing.hasSaveableChanges && racing.document.page(at: 0)!.annotations.contains { $0.contents == "During Save" })
racing.undo()
precondition(!racing.hasChanges && racing.document.page(at: 0)!.annotations.contains { $0.contents == "During Save" })
try await racing.saveAsync()
precondition(PDFDocument(url: raceFile)!.page(at: 0)!.annotations.contains { $0.contents == "During Save" })
_ = raceComment

// Imported native annotations retain properties through immutable source references.
let imported = PDFDocument(); let importedPage = PDFPage(); imported.insert(importedPage, at: 0)
let importedAnnotation = PDFAnnotation(bounds: CGRect(x: 20, y: 30, width: 90, height: 40), forType: .square, withProperties: nil)
let customKey = PDFAnnotationKey(rawValue: "/VendorSpecificProperty")
importedAnnotation.setValue("Keep native metadata", forAnnotationKey: customKey)
importedAnnotation.shouldPrint = false; importedAnnotation.color = .systemPurple
importedPage.addAnnotation(importedAnnotation)
HistoryCodec.tag(imported)
let importedData = imported.dataRepresentation()!
let importedLive = PDFDocument(data: importedData)!
let importedID = HistoryCodec.identity(importedLive.page(at: 0)!.annotations[0])
let deletion = HistoryOperation(changes: [.init(page: 0, id: importedID, before: .source(page: 0, ordinal: 0), after: nil, beforeIndex: 0, afterIndex: nil)])
try deletion.apply(to: importedLive, source: imported)
precondition(importedLive.page(at: 0)!.annotations.isEmpty)
try deletion.apply(to: importedLive, source: imported, reverse: true)
let restoredNative = importedLive.page(at: 0)!.annotations[0]
precondition(restoredNative.value(forAnnotationKey: customKey) as? String == "Keep native metadata")
precondition(!restoredNative.shouldPrint && restoredNative.bounds == importedAnnotation.bounds)
print("PASS: forbidden main-thread work probe, exact backlog bound, concurrent Save/comments, captured saved state, lossless imported annotation undo")

// Cancel Close becomes available at 250 ms, without relying on wall-clock timing.
let closeClock = ManualActivityClock()
let closeActivities = BackgroundActivityRegistry(now: closeClock.now, sleep: closeClock.sleep)
var cancelledClose = false
let closing = closeActivities.begin("Finishing saves", document: selected, blocksEditing: true, cancel: { cancelledClose = true })
precondition(closeActivities.activity(for: selected)?.cancel == nil)
await closeClock.waitForSleepers(1)
closeClock.advance(to: 250_000_000)
await closeActivities.waitUntilCancellable(closing)
closeActivities.activity(for: selected)?.cancel?()
precondition(cancelledClose)
await closeActivities.end(closing)?.value
precondition(!closeActivities.blocksEditing(selected) && closeActivities.activity(for: selected) == nil)
let overlapClock = ManualActivityClock()
let overlap = BackgroundActivityRegistry(now: overlapClock.now, sleep: overlapClock.sleep)
overlap.name(document: other, filename: "Other.pdf")
let maintenance = overlap.begin("Updating recovery", document: selected)
let foreground = overlap.begin("Saving document", document: other)
precondition(overlap.activity(for: selected)?.displayLabel(for: selected) == "Saving document: Other.pdf")
let foregroundHidden = overlap.end(foreground)!
await overlapClock.waitForSleepers(1)
overlapClock.advance(to: 150_000_000)
await foregroundHidden.value
precondition(overlap.activity(for: selected)?.label == "Updating recovery")
await overlap.end(maintenance)?.value
print("PASS: deterministic Cancel Close threshold, activity priority, and cross-document labels")

// Every drawing tool and text-markup kind uses a reversible, serializable value payload.
let toolsDoc = PDFDocument(); toolsDoc.insert(PDFPage(), at: 0)
var toolsOperation = HistoryOperation()
var expectedDrawings: [PDFDrawing] = []
for (index, kind) in PDFDrawing.Kind.allCases.enumerated() {
    var drawing = PDFDrawing(kind: kind, style: .standard(for: kind),
        points: [CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 70)], text: "Round trip")
    if kind == .signature { drawing.signaturePNG = signature.signaturePNG }
    expectedDrawings.append(drawing)
    toolsOperation.changes.append(.init(page: 0, id: "drawing-" + drawing.id.uuidString,
        before: nil, after: .drawing(drawing), beforeIndex: nil, afterIndex: index))
}
let toolsRoot = root.appendingPathComponent("AllTools")
let toolsJournal = HistoryJournal(root: toolsRoot)
var toolsHistory = DocumentHistory(baseline: toolsDoc.dataRepresentation()!, savedDigest: "tools-start", baselineDigest: "tools-start")
toolsHistory.entries = [HistoryAction(title: "Annotation", page: 1, date: Date(timeIntervalSince1970: 0), operation: toolsOperation, resultDigest: "tools-end")]
toolsHistory.cursor = 1
let toolsRecord = RecoveryRecord(version: 2, file: RecentDocument(url: file), history: toolsHistory, readingState: PDFReadingState())
try await toolsJournal.save(toolsRecord)
let toolsLoaded = try await Task.detached { try RecoveryStore(root: toolsRoot).record(toolsRecord.id) }.value!
let toolsData = try await toolsJournal.materialize(toolsLoaded.history)
let toolsReopened = PDFDocument(data: toolsData)!
precondition(toolsReopened.page(at: 0)!.annotations.compactMap(PDFDrawing.read) == expectedDrawings)
try toolsOperation.apply(to: toolsReopened, source: toolsDoc, reverse: true)
precondition(toolsReopened.page(at: 0)!.annotations.isEmpty)
for kind in PDFTextMarkup.allCases {
    let style = PDFMarkupStyle(color: .yellow)
    let originalMarkup = PDFMarkup.makeAnnotation(kind, style: style,
        lines: [CGRect(x: 10, y: 10, width: 120, height: 14)], dark: true)!
    let snapshot = AnnotationSnapshot.markup(MarkupSnapshot(originalMarkup))
    let decoded = try JSONDecoder().decode(AnnotationSnapshot.self, from: JSONEncoder().encode(snapshot))
    let restored = try decoded.make(source: toolsDoc)
    precondition(restored.bounds == originalMarkup.bounds && PDFMarkup(restored)?.kind == kind)
    precondition(PDFMarkup(restored)?.style == style)
}
print("PASS: all drawing tools, persisted assets, ordered recovery, inverse operations, and text-markup payloads")

// A failure of local protection does not prevent writing a document copy elsewhere.
let unavailableRoot = root.appendingPathComponent("UnavailableRecovery")
let unavailableFile = root.appendingPathComponent("UnavailableSource.pdf")
try original.write(to: unavailableFile)
let unavailable = OpenedDocument(recentFile: RecentDocument(url: unavailableFile), document: PDFDocument(data: original)!,
    data: original, url: unavailableFile, recoveryStore: RecoveryStore(root: unavailableRoot),
    historyJournal: HistoryJournal(root: unavailableRoot, fault: { stage in
        if stage == "beforeTransaction" { throw HistoryFailure.storage("Injected unavailable recovery volume") }
    }))
await unavailable.waitForHistory()
unavailable.rotate(page: 0, by: 90)
do { try await unavailable.flushHistory(); fatalError("Storage failure must be reported") } catch {}
precondition(!unavailable.editingBlocked && unavailable.recoveryError != nil)
let rescue = root.appendingPathComponent("Rescued.pdf")
try await unavailable.writeAsync(to: rescue)
precondition(PDFDocument(url: rescue)!.page(at: 0)!.rotation == 90)
precondition(PDFDocument(url: unavailableFile)!.page(at: 0)!.rotation == 0)
precondition(unavailable.recoveryError != nil)
precondition(afterFailure.history.baseline == beforeFailure.history.baseline)
precondition(afterFailure.history.checkpointData == beforeFailure.history.checkpointData)
print("PASS: Save As escape hatch preserves original and visible edits during a recovery failure")

let atomic = PDFDocument()
atomic.insert(PDFPage(), at: 0)
let goodRotation = HistoryOperation(rotations: [.init(page: 0, before: 0, after: 90)])
let invalidRotation = HistoryOperation(rotations: [.init(page: 3, before: 0, after: 90)])
do {
    try PreparedHistoryMutation([goodRotation, invalidRotation], document: atomic, source: atomic, reverse: false).apply()
    fatalError("An invalid transition must throw")
} catch {}
precondition(atomic.page(at: 0)!.rotation == 0)

let originalRescue = root.appendingPathComponent("Original-rescue.pdf")
try original.write(to: originalRescue)
let recoveryFailure = OpenedDocument(recentFile: RecentDocument(url: originalRescue), document: PDFDocument(data: original)!,
    data: original, url: originalRescue, recoveryStore: RecoveryStore(root: unavailableRoot),
    historyJournal: HistoryJournal(root: unavailableRoot, fault: { stage in
        if stage == "beforeTransaction" { throw HistoryFailure.storage("Injected write failure") }
    }))
await recoveryFailure.waitForHistory()
recoveryFailure.rotate(page: 0, by: 90)
do { try await recoveryFailure.flushHistory(); fatalError("Injected write failure must throw") } catch {}
try await recoveryFailure.saveAsync()
precondition(PDFDocument(url: originalRescue)!.page(at: 0)!.rotation == 90 && !recoveryFailure.hasChanges)
try await recoveryFailure.prepareToClose()

let conflictFile = root.appendingPathComponent("Conflict.pdf")
try original.write(to: conflictFile)
let conflictGate = WriterGate(stage: "beforeSourceReplacement")
let conflictRoot = root.appendingPathComponent("Conflict-recovery")
let conflicting = OpenedDocument(recentFile: RecentDocument(url: conflictFile), document: PDFDocument(data: original)!,
    data: original, url: conflictFile, recoveryStore: RecoveryStore(root: conflictRoot),
    historyJournal: HistoryJournal(root: conflictRoot, fault: conflictGate.intercept))
await conflicting.waitForHistory()
conflicting.rotate(page: 0, by: 90)
let conflict = Task { @MainActor in try await conflicting.saveAsync() }
await Task.detached { conflictGate.entered.wait() }.value
let replacement = PDFDocument(data: original)!
replacement.page(at: 0)!.rotation = 180
let replacementBytes = replacement.dataRepresentation()!
try replacementBytes.write(to: conflictFile, options: .atomic)
conflictGate.release.signal()
do { try await conflict.value; fatalError("Replacement must detect an external writer") } catch FileCommitFailure.externalChange {}
precondition(conflicting.hasChanges && PDFDocument(url: conflictFile)!.page(at: 0)!.rotation == 180)
print("PASS: atomic replay preparation, original Save and Close with failed journal, versioned external-change conflict")

let isolatedRoot = root.appendingPathComponent("Isolated-recovery")
let isolatedStore = RecoveryStore(root: isolatedRoot)
let corrupt = isolatedRoot.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
try Data("broken".utf8).write(to: corrupt.appendingPathComponent("session-v3.sqlite"))
var healthy = RecoveryRecord(version: 3, file: RecentDocument(url: file),
    history: DocumentHistory(baseline: original, savedDigest: "initial", baselineDigest: "initial"), readingState: PDFReadingState())
healthy.history.entries = [.init(title: "Rotation", page: 1, date: Date(), operation: goodRotation, resultDigest: "changed")]
healthy.history.cursor = 1
try await HistoryJournal(root: isolatedRoot).save(healthy)
let isolated = try isolatedStore.discover()
precondition(isolated.records.map(\.id) == [healthy.id] && isolated.issues.count == 1)
try RecoverySnapshot.publish(healthy, comments: CommentState(comments: [], draft: nil), commentRevision: 0, generation: UUID(), root: isolatedRoot)
let healthyDB = isolatedRoot.appendingPathComponent(healthy.id.uuidString).appendingPathComponent("session-v3.sqlite")
try Data("broken".utf8).write(to: healthyDB, options: .atomic)
let fallback = try isolatedStore.record(healthy.id)!
precondition(fallback.standaloneSnapshotURL != nil && PDFDocument(data: fallback.history.baseline)!.page(at: 0)!.rotation == 90)
print("PASS: damaged journal isolation and standalone recovery without SQLite")

let maintenanceGate = WriterGate(stage: "beforeMaterialize")
let maintenanceJournal = HistoryJournal(root: isolatedRoot, fault: { maintenanceGate.intercept($0) })
let maintenanceHistory = healthy.history
let maintenanceTask = Task { try await maintenanceJournal.materialize(maintenanceHistory) }
let maintenanceEntered = await Task.detached { maintenanceGate.entered.wait(timeout: .now() + .seconds(5)) == .success }.value
precondition(maintenanceEntered)
do {
    defer { maintenanceGate.release.signal() }
    let anotherFile = root.appendingPathComponent("Independent-save.pdf")
    try original.write(to: anotherFile)
    let independent = OpenedDocument(recentFile: RecentDocument(url: anotherFile), document: PDFDocument(data: original)!,
        data: original, url: anotherFile, recoveryStore: isolatedStore)
    await independent.waitForHistory()
    independent.rotate(page: 0, by: 90)
    try await independent.flushHistory()
    try await independent.saveAsync()
    precondition(PDFDocument(url: anotherFile)!.page(at: 0)!.rotation == 90)
}
_ = try await maintenanceTask.value
print("PASS: blocked maintenance leaves another session's journal and Save available")

let smallCrashPDF = PDFDocument()
smallCrashPDF.insert(PDFPage(), at: 0)
let smallCrashBytes = smallCrashPDF.dataRepresentation()!
for boundary in ["beforeSourceReplacement", "afterSourceReplacement"] {
    for index in 0..<crashTrials {
        let crashRoot = root.appendingPathComponent("\(boundary)-\(index)")
        try FileManager.default.createDirectory(at: crashRoot, withIntermediateDirectories: true)
        let pdf = crashRoot.appendingPathComponent("Commit.pdf")
        try smallCrashBytes.write(to: pdf)
        var record = RecoveryRecord(version: 3, file: RecentDocument(url: pdf),
            history: DocumentHistory(baseline: smallCrashBytes, savedDigest: "initial", baselineDigest: "initial"), readingState: PDFReadingState())
        record.history.entries = [.init(title: "Rotation", page: 1, date: Date(), operation: goodRotation, resultDigest: "changed")]
        record.history.cursor = 1
        let journal = HistoryJournal(root: crashRoot)
        try await journal.save(record)
        await journal.close(record.id)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--save-interrupt", crashRoot.path, record.id.uuidString, boundary]
        try child.run()
        await Task.detached { child.waitUntilExit() }.value
        precondition(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
        let after = boundary == "afterSourceReplacement"
        let repaired = try RecoveryStore(root: crashRoot).record(record.id)!
        precondition(repaired.history.savedDigest == (after ? "changed" : "initial") && repaired.needsRecovery == !after)
        precondition(PDFDocument(url: pdf)!.page(at: 0)!.rotation == (after ? 90 : 0))
    }
}
print("PASS: \(5 * crashTrials) process interruptions across five journal and file publication boundaries")

var seed: UInt64 = 0x5245564953494F4E
var model = [0]
var cursor = 0
var timeline = DocumentHistory(baseline: smallCrashBytes, savedDigest: "start", baselineDigest: "start")
let modelPDF = PDFDocument(data: smallCrashBytes)!
for index in 0..<4_000 {
    seed = seed &* 2_862_933_555_777_941_757 &+ 3_037_000_493
    let choice = Int((seed >> 32) % 4)
    switch choice {
    case 0, 1:
        let before = model[cursor]
        let next = (before + 90) % 360
        let operation = HistoryOperation(rotations: [.init(page: 0, before: before, after: next)])
        let action = HistoryAction(title: "Rotate", page: 1, date: Date(), operation: operation,
            sequence: index + 1, resultDigest: String(index + 1))
        try operation.apply(to: modelPDF, source: modelPDF)
        HistoryEngine.accept(action, in: &timeline, replacingFuture: cursor + 1 < model.count)
        model = Array(model.prefix(cursor + 1)) + [next]
        cursor += 1
    default:
        let destination = min(model.count - 1, max(0, cursor + (choice == 2 ? -1 : 1)))
        let transition = try HistoryEngine.transition(in: timeline, to: destination)
        try PreparedHistoryMutation(transition.operations, document: modelPDF, source: modelPDF, reverse: transition.reverse).apply()
        timeline.cursor = destination
        cursor = destination
    }
    precondition(timeline.cursor == cursor && timeline.entries.count + 1 == model.count)
    precondition(modelPDF.page(at: 0)!.rotation == model[cursor])
}
print("PASS: 4,000 deterministic edit, undo, redo, and branch transitions against a reference model")
