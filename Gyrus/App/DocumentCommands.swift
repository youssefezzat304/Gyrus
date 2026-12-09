import SwiftUI

struct DocumentActions {
    let open: () -> Void
    let save: (() -> Void)?
    let saveAs: (() -> Void)?
    let exportImage: ((Bool) -> Void)?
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
            Button("Open…") { actions?.open() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(actions == nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { actions?.save?() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(actions?.save == nil)
            Button("Save As…") { actions?.saveAs?() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(actions?.saveAs == nil)
            Divider()
            Button("Export Annotated Image…") { actions?.exportImage?(false) }
                .disabled(actions?.exportImage == nil)
            Button("Export PDF…") { actions?.exportImage?(true) }
                .disabled(actions?.exportImage == nil)
        }
    }
}
