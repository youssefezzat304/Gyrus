import SwiftUI
import PDFKit
import UniformTypeIdentifiers

struct HistorySidebar: View {
    @Bindable var tab: OpenedDocument
    @State private var confirmsClear = false

    private var canRestore: Bool {
        tab.canMoveHistory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("History").font(.headline)
                Spacer()
                Menu {
                    Button("Clear History…", role: .destructive) { confirmsClear = true }
                        .disabled(tab.historyEntries.isEmpty || tab.editingBlocked || tab.showsHistoryBranchWarning)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 28, height: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("History options")
            }
            .padding(.bottom, 10)
            if let error = tab.recoveryError { Text(error).font(.caption).foregroundStyle(.red).padding(.bottom, 8) }
            if !canRestore {
                Text("Finish or cancel the open edit before restoring history.")
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if tab.historyEntries.isEmpty {
                        Text("No history").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                    } else {
                        ForEach(Array(tab.historyEntries.enumerated()).reversed(), id: \.element.id) { index, entry in
                            historyRow(entry.displayTitle, position: index + 1)
                        }
                        historyRow("Starting Point", position: 0)
                    }
                }
            }
        }
        .padding(12)
        .confirmationDialog("Clear this document’s history?", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { tab.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All undo and redo steps will be permanently deleted. Your current document and comments will stay as they are.")
        }
    }

    private func historyRow(_ title: String, position: Int) -> some View {
        let current = tab.historyCursor == position
        let future = position > tab.historyCursor
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(future ? .secondary : .primary)
                Spacer(minLength: 4)
                if current {
                    Image(systemName: "circle.fill").font(.system(size: 6))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("Current state")
                }
                ReaderButton("Restore to here", symbol: "arrow.uturn.backward",
                             action: canRestore && !current ? { tab.restoreHistory(to: position) } : nil)
                    .help("Restore to here")
            }
            .padding(.vertical, 4)
            .opacity(future ? 0.5 : 1)
            .accessibilityElement(children: .contain)
            .accessibilityValue(current ? "Current state" : future ? "Inactive, available to restore" : "Applied")
        }
    }
}

struct RecoveryManager: View {
    let restore: (RecoveryRecord) async throws -> Void
    @State private var records: [RecoveryRecord] = []
    @State private var commentDrafts: [(URL, CommentState)] = []
    @State private var commentTrash: [ArchivedComments] = []
    @State private var deleteID: UUID?
    @State private var confirmDelete = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Document Recovery").font(.title2)
            Text("Discarded work stays in Recovery Trash for 7 days. Originals are never deleted.")
            if let error { Text(error).foregroundStyle(.red) }
            if !commentDrafts.isEmpty {
                Text("Unsubmitted comment drafts").font(.headline)
                ForEach(commentDrafts, id: \.0) { url, state in
                    HStack {
                        Text(state.file?.filename ?? "Comment draft")
                        Spacer()
                        Button("Restore Draft") { recoverComment(state, source: url.appendingPathExtension("source.pdf"), draftURL: url) }
                        Button("Move to Trash") { moveDraftToTrash(url, state: state) }
                    }
                }
            }
            if !commentTrash.isEmpty {
                Text("Recovery Trash — comments").font(.headline)
                ForEach(commentTrash) { item in
                    HStack {
                        Text(item.state.file?.filename ?? "Comment")
                        Text("Expires \(item.discardedAt.addingTimeInterval(7 * 86400).formatted())").font(.caption)
                        Spacer()
                        Button("Restore Copy") { recoverComment(item.state, source: item.source) }
                    }
                }
            }
            List(records.filter { $0.needsRecovery || $0.discardedAt != nil }) { record in
                HStack {
                    VStack(alignment: .leading) {
                        Text(record.file.filename)
                        if record.standaloneSnapshotURL != nil {
                            Text("Recovery PDF from \(record.updatedAt.formatted()). More recent edits may be missing.")
                                .font(.caption)
                        }
                        if let date = record.discardedAt {
                            Text("Trash expires \(date.addingTimeInterval(7 * 86400).formatted())").font(.caption)
                        }
                    }
                    Spacer()
                    Button("Restore") {
                        Task { @MainActor in
                            do { try await restore(record); dismiss() } catch { self.error = error.localizedDescription }
                        }
                    }
                    if let snapshot = record.standaloneSnapshotURL {
                        Button("Reveal PDF") { NSWorkspace.shared.activateFileViewerSelecting([snapshot]) }
                        Button("Export PDF…") { exportSnapshot(snapshot, filename: record.file.filename) }
                    } else if record.discardedAt == nil {
                        Button("Move to Trash") { update(record) }
                    } else {
                        Button("Delete Permanently", role: .destructive) {
                            deleteID = record.id
                            confirmDelete = true
                        }
                    }
                }
            }
            HStack {
                Button("Review Later") { dismiss() }
                Spacer()
                Button("Empty Recovery Trash", role: .destructive) { deleteID = nil; confirmDelete = true }
            }
        }.padding(20).frame(width: 720, height: 420).onAppear { reload() }
        .confirmationDialog("Permanently delete recovery copies? This cannot be undone.", isPresented: $confirmDelete) {
            Button("Delete Permanently", role: .destructive) {
                let targets = records.filter { record in deleteID.map { $0 == record.id } ?? (record.discardedAt != nil) }
                let comments = deleteID == nil ? commentTrash : []
                Task { @MainActor in
                    let activity = BackgroundActivityRegistry.shared.begin("Updating recovery", document: UUID(), priority: 2)
                    defer { BackgroundActivityRegistry.shared.end(activity) }
                    do {
                        for record in targets { await HistoryJournal.shared.close(record.id) }
                        try await Task.detached {
                            for record in targets { try RecoveryStore.shared.delete(record.id) }
                            for item in comments { try CommentRecovery.delete(item, root: RecoveryStore.shared.root) }
                        }.value
                        reload()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    private func exportSnapshot(_ snapshot: URL, filename: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = (filename as NSString).deletingPathExtension + " Recovered.pdf"
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor in
                do {
                    try await Task.detached {
                        let access = destination.startAccessingSecurityScopedResource()
                        defer { if access { destination.stopAccessingSecurityScopedResource() } }
                        let version = DestinationVersion(destination, package: false)
                        let data = try Data(contentsOf: snapshot, options: .mappedIfSafe)
                        let staged = try FileCommitCoordinator.stage(data, image: nil, at: destination)
                        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
                        try FileCommitCoordinator.replace(staged, destination: destination, expected: version)
                    }.value
                } catch { self.error = error.localizedDescription }
            }
        }
    }
    private func moveDraftToTrash(_ url: URL, state: CommentState) {
        Task { @MainActor in
        let activity = BackgroundActivityRegistry.shared.begin("Updating recovery", document: UUID(), priority: 2)
        defer { BackgroundActivityRegistry.shared.end(activity) }
        do {
            let active = RecoveryLifecycle.windows.values.flatMap { $0.1 }.first { $0.commentDraftStorageURL == url }
            if let active {
                active.cancelCommentDraft()
                try await active.flushCommentsAsync()
            } else {
                try await Task.detached {
                let item = ArchivedComments(id: UUID(), state: state, source: url.appendingPathExtension("source.pdf"), discardedAt: Date())
                let folder = RecoveryStore.shared.root.appendingPathComponent("CommentTrash")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(item).write(to: folder.appendingPathComponent(item.id.uuidString + ".json"), options: .atomic)
                try CommentRecovery.clearDraft(at: url, state: state)
                }.value
            }
            reload()
        } catch { self.error = error.localizedDescription }
        }
    }

    private func recoverComment(_ state: CommentState, source: URL, draftURL: URL? = nil) {
        Task { @MainActor in
        let activity = BackgroundActivityRegistry.shared.begin("Restoring document", document: UUID(), priority: 3)
        defer { BackgroundActivityRegistry.shared.end(activity) }
        do {
            let record = try await Task.detached { () throws -> RecoveryRecord in
            guard let file = state.file else { throw HistoryFailure.invalid }
            let resolved = try? file.resolveURL()
            let access = resolved?.startAccessingSecurityScopedResource() ?? false
            defer { if access { resolved?.stopAccessingSecurityScopedResource() } }
            let original: Data?
            if let resolved, ImageDocumentIO.isPackage(resolved) {
                original = try? Data(contentsOf: resolved.appendingPathComponent("annotations.pdf"))
            } else if let resolved, resolved.pathExtension.lowercased() == "pdf" {
                original = try? Data(contentsOf: resolved)
            } else { original = nil }
            let bytes = try original ?? Data(contentsOf: source)
            guard let document = PDFDocument(data: bytes) else { throw HistoryFailure.invalid }
            CommentIO.apply(state, to: document)
            guard let data = document.dataRepresentation() else { throw HistoryFailure.invalid }
            var record = RecoveryRecord(file: file,
                history: DocumentHistory(baseline: data, savedDigest: "recovered-comments", baselineDigest: ImageDocumentIO.digest(data)),
                readingState: PDFReadingState())
            record.independentComments = state
            if let resolved, ImageDocumentIO.isPackage(resolved), let image = try? ImageDocumentIO.readPackage(resolved) {
                record.imageSource = image.source
                record.imageMetadata = image.metadata
            } else if let resolved, ImageDocumentIO.isImage(resolved), let imageData = try? Data(contentsOf: resolved),
                      let image = try? ImageDocumentIO.decode(imageData, filename: file.filename) {
                record.imageSource = image.source
                record.imageMetadata = image.metadata
            } else {
                let original = source.deletingPathExtension().deletingPathExtension().appendingPathExtension("source.image")
                if let imageData = try? Data(contentsOf: original),
                   let metadata = try? JSONDecoder().decode(ImageDocumentIO.Metadata.self, from: Data(contentsOf: original.appendingPathExtension("json"))) {
                    record.imageSource = imageData
                    record.imageMetadata = metadata
                }
            }
            if let draft = state.draft, let first = draft.regions.first {
                record.commentDraft = draft.text
                record.commentPage = first.page
                record.commentBounds = first.bounds
                record.commentDraftHost = draft.host
                if draft.isTextSelection {
                    record.commentRegions = draft.regions.map { RecoveryCommentRegion(page: $0.page, bounds: $0.bounds) }
                }
            }
            // The common restore path verifies the new copy before removing this temporary record.
            try RecoveryStore.shared.save(record)
            return record
            }.value
            try await restore(record)
            if let draftURL { moveDraftToTrash(draftURL, state: state) }
            dismiss()
        } catch { self.error = error.localizedDescription }
        }
    }
    private func reload() {
        Task { @MainActor in
            let activity = BackgroundActivityRegistry.shared.begin("Reading recovery", document: UUID(), priority: -1)
            defer { BackgroundActivityRegistry.shared.end(activity) }
            do {
                let root = RecoveryStore.shared.root
                let result = try await Task.detached {
                    let store = RecoveryStore(root: root)
                    try? store.purge()
                    return (try store.discover(), CommentRecovery.discover(root: root))
                }.value
                let active = Set(RecoveryLifecycle.windows.values.flatMap { $0.1 }.map(\.recoveryIdentity))
                records = result.0.records.filter { !active.contains($0.id) }
                error = (result.0.issues + result.1.issues).first
                commentDrafts = result.1.drafts; commentTrash = result.1.trash
            } catch { self.error = error.localizedDescription }
        }
    }
    private func update(_ summary: RecoveryRecord) {
        Task { @MainActor in
            let activity = BackgroundActivityRegistry.shared.begin("Updating recovery", document: UUID(), priority: 2)
            defer { BackgroundActivityRegistry.shared.end(activity) }
            do {
                await HistoryJournal.shared.close(summary.id)
                try await Task.detached { try RecoveryStore.shared.moveToTrash(summary.id) }.value
                reload()
            } catch { self.error = error.localizedDescription }
        }
    }
}
