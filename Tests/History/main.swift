import AppKit
import PDFKit

func check(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fatalError(message) }
}

// Exercise the timeline without PDFKit state.
var timeline = HistoryEngine<Int>()
let originalRevision = timeline.currentRevisionID
let first = HistoryEntry(title: "First", pages: [1], payload: 1, retainedBytes: 16)
let second = HistoryEntry(title: "Second", pages: [1], payload: 2, retainedBytes: 16)
timeline.commit(first)
timeline.commit(second)
check(timeline.currentRevisionID == second.revisionID, "Commit advances the revision")
check(timeline.transition(to: 0).map(\.entry.id) == [second.id, first.id], "Reverse order")
timeline.finishRestoration(to: 1)
check(timeline.hasFuture && timeline.canRedo, "Future revisions remain reachable")
let third = HistoryEntry(title: "Third", pages: [1], payload: 3, retainedBytes: 32)
timeline.commit(third)
check(timeline.entries.map(\.id) == [first.id, third.id] && timeline.retainedBytes == 48, "Truncation releases future entries")
timeline.invalidate(third.id)
check(!timeline.canUndo, "Invalid transition blocks navigation")
timeline.clear()
check(timeline.currentRevisionID == third.revisionID && timeline.currentRevisionID != originalRevision && timeline.entries.isEmpty, "Clearing preserves current revision identity")

let app = NSApplication.shared
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
func document(_ name: String) throws -> OpenedDocument {
    let pdf = PDFDocument()
    for index in 0..<2 { pdf.insert(PDFPage(), at: index) }
    let url = root.appendingPathComponent(name + ".pdf")
    let data = pdf.dataRepresentation()!
    try data.write(to: url)
    return OpenedDocument(recentFile: RecentDocument(url: url), document: pdf, data: data, url: url)
}
let tab = try document("History")
let page = tab.document.page(at: 0)!
let baseline = tab.currentRevisionID
let drawing = PDFDrawing(kind: .rectangle, style: .standard(for: .rectangle), points: [CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 90)])
check(tab.editDrawings(on: page, putting: [drawing]), "Create drawing")
let created = tab.currentRevisionID
var moved = drawing
moved.points = [CGPoint(x: 15, y: 15), CGPoint(x: 95, y: 95)]
check(tab.editDrawings(on: page, putting: [moved]), "Move drawing")
let movedRevision = tab.currentRevisionID
check(tab.history.entries.count == 2, "Gesture commits once")
tab.undo()
check(tab.currentRevisionID == created && PDFDrawing.read(page.annotations[0]) == drawing, "Undo restores drawing state")
tab.redo()
check(tab.currentRevisionID == movedRevision && PDFDrawing.read(page.annotations[0]) == moved, "Redo restores drawing state")
tab.restoreRevision(baseline)
check(page.annotations.isEmpty && !tab.hasChanges, "Jump restores initial state")
tab.confirmTruncation = { false }
check(!tab.editDrawings(on: page, putting: [drawing]) && tab.history.entries.count == 2 && page.annotations.isEmpty, "Cancelled truncation preserves future revisions")
tab.confirmTruncation = { true }
check(tab.editDrawings(on: page, putting: [drawing]) && tab.history.entries.count == 1, "Confirmed truncation commits after execution")
check(!tab.editDrawings(on: page, putting: [drawing]) && tab.history.entries.count == 1, "No-op produces zero transactions")
try tab.save()
let saved = tab.savedRevisionID
check(!tab.hasChanges && tab.canUndo, "Save retains History")
tab.rotate(page: 0, by: 90)
check(tab.hasChanges && page.rotation == 90, "Rotation participates")
tab.clearHistory(confirm: false)
check(tab.hasChanges && tab.savedRevisionID == saved && !tab.canUndo, "Clearing dirty History preserves saved ID")

// A multi-object failure rolls back the full operation, and failed rollback locks the document.
let other = PDFDrawing(kind: .rectangle, style: .standard(for: .rectangle), points: [CGPoint(x: 100, y: 100), CGPoint(x: 160, y: 160)])
let before = tab.currentRevisionID
struct InjectedFailure: Error {}
tab.transactionEngine.fault = { _ in throw InjectedFailure() }
check(!tab.editDrawings(on: page, putting: [other], removing: [drawing.id]), "Injected execution failure")
check(tab.currentRevisionID == before && page.annotations.count == 1 && PDFDrawing.read(page.annotations[0]) == drawing, "Verified rollback restores content and revision")
tab.transactionEngine.rollbackFault = { _ in throw InjectedFailure() }
check(!tab.editDrawings(on: page, putting: [other]) && tab.integrityBlocked, "Unverified rollback blocks document")
check(!tab.canModify && !tab.canSaveAs, "Inconsistent state cannot be edited or saved")
tab.transactionEngine.fault = nil
tab.transactionEngine.rollbackFault = nil
tab.retryRollback()
check(!tab.integrityBlocked && tab.currentRevisionID == before && page.annotations.count == 1, "Verified recovery unlocks prior state")

// Native annotation resources remain independent after rematerialization.
let native = PDFAnnotation(bounds: CGRect(x: 5, y: 5, width: 30, height: 20), forType: .text, withProperties: nil)
native.contents = "Original"
native.userName = "Author"
native.color = .systemYellow
let custom = PDFAnnotationKey(rawValue: "/HistoryFixture")
check(native.setValue("metadata", forAnnotationKey: custom), "Native custom property")
let snapshot = try AnnotationSnapshot(native, displayed: true)
let restored = try snapshot.make()
restored.contents = "Changed"
let again = try snapshot.make()
check(again.contents == "Original" && again.userName == "Author" && again.value(forAnnotationKey: custom) as? String == "metadata", "Historical native resources are immutable")

// A native removal and restoration preserve page ordering and appearance after a PDF round trip.
let nativePDF = PDFDocument()
let nativePage = PDFPage()
nativePDF.insert(nativePage, at: 0)
let background = PDFAnnotation(bounds: CGRect(x: 2, y: 2, width: 40, height: 40), forType: .square, withProperties: nil)
background.color = .systemBlue
nativePage.addAnnotation(background)
nativePage.addAnnotation(native)
let reopened = PDFDocument(data: nativePDF.dataRepresentation()!)!
let reopenedPage = reopened.page(at: 0)!
let nativeBefore = reopenedPage.annotations
let originalAppearance = reopenedPage.thumbnail(of: CGSize(width: 128, height: 128), for: .cropBox).tiffRepresentation
let engine = TransactionEngine()
let deletion = try engine.adapter.changes(on: reopenedPage, next: Array(nativeBefore.dropLast()), replacing: [],
                                         affected: [nativeBefore.last!], displayed: { $0.shouldDisplay })!
let operation = PDFTransaction(pages: [deletion])
let nativeEntry = HistoryEntry(title: "Remove Native Annotation", pages: [1], payload: operation, retainedBytes: operation.retainedBytes)
try engine.execute([(nativeEntry, false)], on: reopened)
try engine.execute([(nativeEntry, true)], on: reopened)
check(reopenedPage.annotations.map(\.type) == nativeBefore.map(\.type), "Native ordering is restored")
check(reopenedPage.annotations.last?.value(forAnnotationKey: custom) as? String == "metadata", "Third-party metadata survives restoration")
check(reopenedPage.thumbnail(of: CGSize(width: 128, height: 128), for: .cropBox).tiffRepresentation == originalAppearance, "Native appearance survives restoration")

// Comment deletion preserves the underlying annotation and restores the same field on undo.
let comments = try document("Comments")
let commentsPage = comments.document.page(at: 0)!
let note = PDFDrawing(kind: .note, style: .standard(for: .note), points: [CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 90)], text: "Drawing text")
check(comments.editDrawings(on: commentsPage, putting: [note]), "Create note drawing")
let attached = comments.addPageComment("Attached comment", to: .drawing(commentsPage, note.id))!
let beforeDelete = comments.currentRevisionID
check(comments.deleteComment(attached), "Delete attached comment")
check(commentsPage.annotations.count == 1 && PDFDrawing.read(commentsPage.annotations[0]) == note &&
      PDFMarkup.commentText(in: commentsPage.annotations[0]) == nil, "Deleting a comment preserves its drawing and text")
check(comments.history.entries.last?.title == "Delete Comment", "Deletion creates a History entry")
comments.undo()
check(comments.currentRevisionID == beforeDelete && PDFMarkup.commentText(in: commentsPage.annotations[0]) == "Attached comment", "Undo restores the deleted metadata field")
comments.redo()
check(PDFMarkup.commentText(in: commentsPage.annotations[0]) == nil, "Redo removes only the comment")
let point = comments.addPageComment("Point comment", to: .point(commentsPage, CGRect(x: 100, y: 100, width: 20, height: 20)))!
check(comments.deleteComment(point) && commentsPage.annotations.count == 1, "Standalone comment is removed")
comments.undo()
check(commentsPage.annotations.count == 2 && commentsPage.annotations.contains { $0.contents == "Point comment" }, "Undo restores the standalone comment")
comments.redo()
check(commentsPage.annotations.count == 1, "Redo removes the standalone comment")

let groupedPDF = PDFDocument()
let groupID = UUID().uuidString
for index in 0..<2 {
    let page = PDFPage()
    page.addAnnotation(PDFMarkup.makeComment("Across pages", lines: [CGRect(x: 10, y: 10, width: 60, height: 12)], id: groupID)!)
    groupedPDF.insert(page, at: index)
}
let groupURL = root.appendingPathComponent("GroupedComments.pdf")
let grouped = OpenedDocument(recentFile: RecentDocument(url: groupURL), document: groupedPDF, data: groupedPDF.dataRepresentation()!, url: groupURL)
check(grouped.deleteComment(groupedPDF.page(at: 0)!.annotations[0]), "Delete a multi-page comment")
check(grouped.history.entries.count == 1 && grouped.history.entries[0].pages == [1, 2] &&
      (0..<2).allSatisfy { groupedPDF.page(at: $0)!.annotations.isEmpty }, "Multi-page deletion is one atomic transaction")
grouped.undo()
check((0..<2).allSatisfy { PDFMarkup.commentText(in: groupedPDF.page(at: $0)!.annotations[0]) == "Across pages" }, "Undo restores every comment fragment")

// Markdown toolbar edits keep UTF-16 ranges, selections and line endings intact.
func formatted(_ command: CommentMarkdownCommand, _ source: String, _ selection: NSRange) -> (String, NSRange) {
    let edit = command.edit(source, selection: selection)!
    return ((source as NSString).replacingCharacters(in: edit.range, with: edit.replacement), edit.selection)
}
let bold = formatted(.bold, "Hello 🐙", NSRange(location: 6, length: 2))
check(bold.0 == "Hello **🐙**" && bold.1 == NSRange(location: 8, length: 2), "Inline formatting preserves Unicode selection")
check(formatted(.bold, bold.0, bold.1).0 == "Hello 🐙", "Bold toggles off around a selection")
check(formatted(.italic, "**bold**", NSRange(location: 2, length: 4)).0 == "***bold***", "Italic preserves existing bold formatting")
let empty = formatted(.bold, "", NSRange(location: 0, length: 0))
check(empty.0 == "****" && empty.1.location == 2, "Empty selection inserts paired delimiters")
check(formatted(.numberedList, "one\r\ntwo\r\n", NSRange(location: 0, length: 10)).0 == "1. one\r\n2. two\r\n", "List formatting preserves line endings")
check(formatted(.bullets, "", NSRange(location: 0, length: 0)).0 == "- ", "Empty line can start a list")

// Page rotation and restoration across independent sessions must stay isolated.
let separate = try document("Separate")
let separateRevision = separate.currentRevisionID
var seed: UInt64 = 12345
var expectedStates = [(tab.document.page(at: 0)!.rotation, tab.document.page(at: 1)!.rotation)]
var expectedCursor = 0
for _ in 0..<500 {
    seed = seed &* 6364136223846793005 &+ 1
    switch seed % 4 {
    case 0:
        tab.undo()
        expectedCursor = max(0, expectedCursor - 1)
    case 1:
        tab.redo()
        expectedCursor = min(expectedStates.count - 1, expectedCursor + 1)
    case 2:
        tab.rotate(page: 1, by: 90)
        let previous = expectedStates[expectedCursor]
        expectedStates.removeSubrange((expectedCursor + 1)..<expectedStates.count)
        expectedStates.append((previous.0, (previous.1 + 90) % 360))
        expectedCursor += 1
    default:
        tab.rotate(page: 0, by: -90)
        let previous = expectedStates[expectedCursor]
        expectedStates.removeSubrange((expectedCursor + 1)..<expectedStates.count)
        expectedStates.append(((previous.0 + 270) % 360, previous.1))
        expectedCursor += 1
    }
    check(tab.history.cursor == expectedCursor && tab.document.page(at: 0)?.rotation == expectedStates[expectedCursor].0 && tab.document.page(at: 1)?.rotation == expectedStates[expectedCursor].1, "Randomized transitions match the reference state")
    check(separate.currentRevisionID == separateRevision && separate.document.page(at: 0)?.rotation == 0, "Document isolation")
}
let newLocation = root.appendingPathComponent("Copy.pdf")
try tab.write(to: newLocation)
check(tab.history.entries.isEmpty && !tab.hasChanges && tab.savedRevisionID == tab.currentRevisionID, "Save As establishes a new baseline")

// File replacement and reconciliation are independent of the timeline.
let request = SaveRequest(revision: UUID(), destination: newLocation, data: tab.document.dataRepresentation()!, image: nil,
                          expectedVersion: DestinationVersion(newLocation, package: false), previousPDF: nil, saveAs: false)
let result = SaveService.write(request, fault: { phase in if phase == "afterReplacement" { throw InjectedFailure() } })
if case .success = result {} else { fatalError("A verified replacement must reconcile as successful") }
let fresh = SaveRequest(revision: UUID(), destination: newLocation, data: request.data, image: nil,
                        expectedVersion: DestinationVersion(newLocation, package: false), previousPDF: nil, saveAs: false)
let unchanged = SaveService.write(fresh, fault: { _ in throw InjectedFailure() })
if case .failure = unchanged {} else { fatalError("Pre-replacement failure cannot advance a save") }
let hidden = root.appendingPathComponent("TemporarilyUnavailable.pdf")
let uncertain = SaveService.write(fresh, fault: { phase in
    if phase == "afterReplacement" {
        try FileManager.default.moveItem(at: newLocation, to: hidden)
        throw InjectedFailure()
    }
})
if case .uncertain(let pending) = uncertain {
    try FileManager.default.moveItem(at: hidden, to: newLocation)
    if case .success = SaveService.reconcile(pending) {} else { fatalError("Reconciliation must verify the intended bytes") }
} else { fatalError("An unavailable destination after replacement must be uncertain") }

print("History correctness scenarios passed")
