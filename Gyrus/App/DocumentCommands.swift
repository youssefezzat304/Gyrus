import AppKit
import SwiftUI

struct DocumentActions {
    let open: () -> Void
    let save: (() -> Void)?
    let saveAs: (() -> Void)?
    let exportImage: ((Bool) -> Void)?
    var undo: (() -> Void)? = nil
    var redo: (() -> Void)? = nil
}

private struct DocumentActionsKey: FocusedValueKey {
    typealias Value = DocumentActions
}

extension FocusedValues {
    var documentActions: DocumentActions? {
        get { self[DocumentActionsKey.self] }
        set { self[DocumentActionsKey.self] = newValue }
    }
}

struct DocumentCommands: Commands {
    @FocusedValue(\.documentActions) private var actions

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(CommandShortcut.open.title) { actions?.open() }
                .keyboardShortcut(CommandShortcut.open.binding)
                .disabled(actions == nil)
        }
        CommandGroup(replacing: .undoRedo) {
            Button(CommandShortcut.undo.title) {
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView { editor.undoManager?.undo() }
                else { actions?.undo?() }
            }
            .keyboardShortcut(CommandShortcut.undo.binding)
            .disabled(actions?.undo == nil && (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager?.canUndo != true)
            Button(CommandShortcut.redo.title) {
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView { editor.undoManager?.redo() }
                else { actions?.redo?() }
            }
            .keyboardShortcut(CommandShortcut.redo.binding)
            .disabled(actions?.redo == nil && (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager?.canRedo != true)
        }
        CommandGroup(replacing: .saveItem) {
            Button(CommandShortcut.save.title) { actions?.save?() }
                .keyboardShortcut(CommandShortcut.save.binding)
                .disabled(actions?.save == nil)
            Button(CommandShortcut.saveAs.title) { actions?.saveAs?() }
                .keyboardShortcut(CommandShortcut.saveAs.binding)
                .disabled(actions?.saveAs == nil)
            Divider()
            Button("Export Annotated Image…") { actions?.exportImage?(false) }
                .disabled(actions?.exportImage == nil)
            Button("Export PDF…") { actions?.exportImage?(true) }
                .disabled(actions?.exportImage == nil)
        }
    }
}
