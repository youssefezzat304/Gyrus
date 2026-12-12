import Foundation
import SQLite3
import Darwin
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--interrupt" {
    var connection: OpaquePointer?
    precondition(sqlite3_open(CommandLine.arguments[2], &connection) == SQLITE_OK)
    precondition(sqlite3_exec(connection, "BEGIN IMMEDIATE; UPDATE recovery SET payload=x'00' WHERE id=1;", nil, nil, nil) == SQLITE_OK)
    kill(getpid(), SIGKILL)
    exit(1)
}
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
var history = DocumentHistory(baseline: Data("initial".utf8), savedDigest: "initial")
for i in 0..<600 { try history.record(Data("state-\(i)".utf8), title: "Edit", page: 1, date: Date(timeIntervalSince1970: 0), limit: 64) }
precondition(history.entries.count == 64 && history.cursor == 64)
precondition(try! history.current == Data("state-599".utf8))
history.cursor -= 1
precondition(try! history.current == Data("state-598".utf8))
try history.record(Data("branch".utf8), title: "Branch", page: 1, limit: 64)
precondition(history.cursor == history.entries.count)
let store = RecoveryStore(root: root)
var record = RecoveryRecord(file: RecentDocument(url: root.appendingPathComponent("a.pdf")), history: history, readingState: PDFReadingState())
try store.save(record)
let interrupted = Process()
interrupted.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
interrupted.arguments = ["--interrupt", root.appendingPathComponent(record.id.uuidString + "/session.sqlite").path]
try interrupted.run()
interrupted.waitUntilExit()
precondition(interrupted.terminationReason == .uncaughtSignal)
let loaded = try store.records()
precondition(loaded.count == 1)
precondition(try! loaded[0].history.current == Data("branch".utf8))
record.discardedAt = Date(timeIntervalSince1970: 0)
try store.save(record)
try store.purge(now: Date(timeIntervalSince1970: 7 * 86400 - 1))
precondition(try! store.records().count == 1)
try store.purge(now: Date(timeIntervalSince1970: 7 * 86400))
precondition(try! store.records().isEmpty)
print("PASS: reversible deltas, capacity, branching, SQLite round trip, exact trash expiry")

// Native PDF round trips use semantic assertions, without rendering a window.
import PDFKit
let pdf = PDFDocument()
pdf.insert(PDFPage(), at: 0)
let originalData = pdf.dataRepresentation()!
let pdfURL = root.appendingPathComponent("document.pdf")
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
try originalData.write(to: pdfURL)
let tab = OpenedDocument(recentFile: RecentDocument(url: pdfURL), document: pdf, data: originalData, url: pdfURL, recoveryStore: store)
await tab.waitForHistory()
tab.rotate(page: 0, by: 90)
precondition(tab.hasChanges && tab.canUndo)
precondition(try! Data(contentsOf: pdfURL) == originalData)
tab.undo()
precondition(tab.document.page(at: 0)!.rotation == 0 && !tab.hasChanges && tab.canRedo)
tab.redo()
precondition(tab.document.page(at: 0)!.rotation == 90)
try await tab.saveAsync()
precondition(!tab.hasChanges && tab.canUndo)
let note = PDFDrawing(kind: .note, style: .standard(for: .note), points: [CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 90)], text: "Durable")
precondition(tab.editDrawings(on: tab.document.page(at: 0)!, putting: [note]))
let persisted = tab.recovery!
let decoded = try JSONDecoder().decode(RecoveryRecord.self, from: JSONEncoder().encode(persisted))
let restoredPDF = PDFDocument(data: try decoded.history.current)!
precondition(PDFDrawing.read(restoredPDF.page(at: 0)!.annotations[0])?.text == "Durable")
tab.undo()
precondition(tab.document.page(at: 0)!.annotations.isEmpty && !tab.hasChanges)
try await tab.flushHistory()
if let id = tab.recovery?.id { try store.delete(id) }
print("PASS: native PDF rotation, drawing serialization, dirty markers, original preservation, undo after Save")
let webP = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
let payload = try ImageDocumentIO.decode(webP, filename: "Original.webp")
let imageURL = root.appendingPathComponent("Original.webp")
try webP.write(to: imageURL)
defer { UserDefaults.standard.removeObject(forKey: "ImageCompanion." + imageURL.standardizedFileURL.absoluteString) }
let image = OpenedDocument(recentFile: RecentDocument(url: imageURL), document: PDFDocument(data: payload.pdf)!, data: payload.pdf, url: imageURL, image: payload, recoveryStore: store)
await image.waitForHistory()
image.rotate(page: 0, by: 90)
let packageURL = root.appendingPathComponent("Saved.gyrusimage")
try await image.writeAsync(to: packageURL)
precondition(!image.hasChanges && image.canUndo)
try await image.flushHistory()
let package = try ImageDocumentIO.readPackage(packageURL)
let reopened = OpenedDocument(recentFile: RecentDocument(url: packageURL), document: PDFDocument(data: package.pdf)!, data: package.pdf, url: packageURL, image: package, packageURL: packageURL, recoveryStore: store)
await reopened.waitForHistory()
precondition(reopened.canUndo && !reopened.hasChanges)
reopened.undo()
precondition(reopened.document.page(at: 0)!.rotation == 0 && reopened.hasChanges)
precondition(try! Data(contentsOf: imageURL) == webP)
var big = DocumentHistory(baseline: Data(), savedDigest: ImageDocumentIO.digest(Data()))
for i in 0..<520 { try big.record(Data("\(i)".utf8), title: "Edit", page: 1, limit: 512) }
precondition(big.entries.count == 512)
big.cursor = 10
let unchanged = try big.current
try big.trim(64)
precondition(try! big.current == unchanged)
precondition(big.cursor == 10 && big.entries.count == 64)
print("PASS: image history across reopening, original-image preservation, 512 limit and reduction with redo")
let draftPage = reopened.document.page(at: 0)!
reopened.workspace.comment = .draft(.point(draftPage, CGRect(x: 5, y: 5, width: 20, height: 20)))
reopened.workspace.commentDraft = "Unsubmitted text"
reopened.captureDraftRecovery()
var draftRecord = reopened.recovery!
draftRecord.id = UUID()
let draftDocument = OpenedDocument(recentFile: draftRecord.file, document: PDFDocument(data: try draftRecord.history.current)!, data: try draftRecord.history.current, url: packageURL, recoveryStore: store)
await draftDocument.waitForHistory()
try await draftDocument.installRecoveredHistory(draftRecord)
precondition(draftDocument.workspace.commentDraft == "Unsubmitted text" && draftDocument.hasUnsubmittedComment)
try await draftDocument.discardRecoveryAsync()
precondition(try! store.records().contains { $0.id == draftRecord.id && $0.discardedAt != nil })
let blockedRoot = root.appendingPathComponent("not-a-directory")
try Data([1]).write(to: blockedRoot)
do {
    try RecoveryStore(root: blockedRoot).save(record)
    fatalError("A failed recovery write must throw")
} catch {}
print("PASS: unfinished draft restoration, discard capture, failed storage reporting")

// Comments autosave independently of unsaved document edits and survive history movement.
let commentURL = root.appendingPathComponent("Comments.pdf")
let commentPDF = PDFDocument()
commentPDF.insert(PDFPage(), at: 0)
let commentData = commentPDF.dataRepresentation()!
try commentData.write(to: commentURL)
let commentTab = OpenedDocument(recentFile: RecentDocument(url: commentURL), document: commentPDF,
    data: commentData, url: commentURL, recoveryStore: store)
await commentTab.waitForHistory()
commentTab.rotate(page: 0, by: 90)
let editCount = commentTab.historyEntries.count
let commentAnnotation = commentTab.addPageComment("First", to: .point(commentTab.document.page(at: 0)!, CGRect(x: 10, y: 10, width: 20, height: 20)))!
precondition(commentTab.updateComment(commentAnnotation, text: "Second"))
precondition(commentTab.updateComment(commentAnnotation, text: "Latest"))
try await commentTab.flushCommentsAsync()
precondition(commentTab.commentSaveError == nil)
precondition(commentTab.historyEntries.count == editCount && commentTab.hasChanges)
let commentOnDisk = PDFDocument(url: commentURL)!
precondition(commentOnDisk.page(at: 0)!.rotation == 0, "Comment autosave must not save the pending rotation")
precondition(commentOnDisk.page(at: 0)!.annotations.isEmpty, "Comment autosave must not rewrite the original")
let localComments = try JSONDecoder().decode(CommentState.self, from: Data(contentsOf: commentTab.commentDraftStorageURL))
precondition(localComments.comments.contains { $0.text == "Latest" })
commentTab.undo()
precondition(commentTab.document.page(at: 0)!.rotation == 0)
precondition(commentTab.document.page(at: 0)!.annotations.contains { $0.contents == "Latest" })
commentTab.redo()
precondition(commentTab.document.page(at: 0)!.rotation == 90)
precondition(commentTab.document.page(at: 0)!.annotations.contains { $0.contents == "Latest" })
let currentComment = commentTab.document.page(at: 0)!.annotations.first { $0.contents == "Latest" }!
precondition(commentTab.updateComment(currentComment, text: ""), "Clearing text must also autosave")
try await commentTab.flushCommentsAsync()
let clearedComments = try JSONDecoder().decode(CommentState.self, from: Data(contentsOf: commentTab.commentDraftStorageURL))
precondition(clearedComments.comments.contains { $0.text.isEmpty })
try await commentTab.saveAsync()
let afterClear = PDFDocument(url: commentURL)!.page(at: 0)!.annotations
precondition(afterClear.contains { $0.type == "Text" && ($0.contents ?? "").isEmpty }, "Saved annotations: \(afterClear.map { ($0.type, $0.contents) })")
// A new draft remains a draft across reopening and is stored separately from document history.
commentTab.workspace.comment = .draft(.point(commentTab.document.page(at: 0)!, CGRect(x: 30, y: 30, width: 18, height: 18)))
commentTab.workspace.commentDraft = "Never submitted"
commentTab.saveCommentDraft()
try await commentTab.flushCommentsAsync()
let commentReopen = OpenedDocument(recentFile: RecentDocument(url: commentURL), document: PDFDocument(url: commentURL)!,
    data: try Data(contentsOf: commentURL), url: commentURL, recoveryStore: store)
await commentReopen.waitForHistory()
precondition(commentReopen.workspace.commentDraft == "Never submitted")
precondition(commentReopen.hasUnsubmittedComment)
print("PASS: local comment autosave, explicit PDF embedding, independent undo/redo, empty edits, draft reopening")

let externallyChanged = PDFDocument()
externallyChanged.insert(PDFPage(), at: 0)
let thirdParty = PDFAnnotation(bounds: CGRect(x: 12, y: 12, width: 18, height: 18), forType: .text, withProperties: nil)
thirdParty.contents = "Added outside Gyrus"
externallyChanged.page(at: 0)!.addAnnotation(thirdParty)
let externalData = externallyChanged.dataRepresentation()!
try externalData.write(to: commentURL, options: .atomic)
let externalTab = OpenedDocument(recentFile: RecentDocument(url: commentURL), document: PDFDocument(data: externalData)!,
    data: externalData, url: commentURL, recoveryStore: store)
await externalTab.waitForHistory()
precondition(!externalTab.hasUnsubmittedComment && externalTab.commentDraftStorageURL != commentTab.commentDraftStorageURL)
let externalPage = externalTab.document.page(at: 0)!
precondition(externalPage.annotations.contains { $0.contents == "Added outside Gyrus" })
precondition(externalTab.addPageComment("Local addition", to: .point(externalPage, CGRect(x: 40, y: 40, width: 18, height: 18))) != nil)
try await externalTab.saveAsync()
let mergedPDF = PDFDocument(url: commentURL)!
let notes = Set(mergedPDF.page(at: 0)!.annotations.compactMap(\.contents))
precondition(notes.contains("Added outside Gyrus") && notes.contains("Local addition"))
let oldDraft = try JSONDecoder().decode(CommentState.self, from: Data(contentsOf: commentTab.commentDraftStorageURL))
precondition(oldDraft.draft?.text == "Never submitted")
print("PASS: stale sidecar isolation, native comments preserved, and earlier draft retained")

let sidecarFailureFile = root.appendingPathComponent("Unavailable-sidecar.pdf")
try originalData.write(to: sidecarFailureFile)
let sidecarFailure = OpenedDocument(recentFile: RecentDocument(url: sidecarFailureFile), document: PDFDocument(data: originalData)!,
    data: originalData, url: sidecarFailureFile, recoveryStore: RecoveryStore(root: blockedRoot))
await sidecarFailure.waitForHistory()
sidecarFailure.rotate(page: 0, by: 90)
let sidecarPage = sidecarFailure.document.page(at: 0)!
precondition(sidecarFailure.addPageComment("Rescue from memory", to: .point(sidecarPage, CGRect(x: 10, y: 10, width: 18, height: 18))) != nil)
do { try await sidecarFailure.flushCommentsAsync(); fatalError("Sidecar write must fail") } catch {}
try await sidecarFailure.saveAsync()
let savedFromMemory = PDFDocument(url: sidecarFailureFile)!
precondition(savedFromMemory.page(at: 0)!.rotation == 90 && savedFromMemory.page(at: 0)!.annotations.contains { $0.contents == "Rescue from memory" })
try await sidecarFailure.prepareToClose()
print("PASS: original Save and Close with both local stores unavailable")
