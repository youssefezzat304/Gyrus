import SwiftUI

struct DocumentActions {
    let open: () -> Void
    let save: (() -> Void)?
    let saveAs: (() -> Void)?
    let exportImage: ((Bool) -> Void)?
    let reviewRecovery: () -> Void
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
        CommandGroup(before: .appSettings) {
            Button("Review Recovery and Trash…") { actions?.reviewRecovery() }
                .disabled(actions == nil)
        }
        CommandGroup(replacing: .newItem) {
            Button(CommandShortcut.open.title) { actions?.open() }
                .keyboardShortcut(CommandShortcut.open.binding)
                .disabled(actions == nil)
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
