import SwiftUI

enum CommandShortcut {
    case open, save, saveAs, undo, redo, find

    var title: String {
        switch self {
        case .open: "Open…"
        case .save: "Save"
        case .saveAs: "Save As…"
        case .undo: "Undo"
        case .redo: "Redo"
        case .find: "Find in This PDF"
        }
    }

    private var letter: Character {
        switch self {
        case .open: "o"
        case .save, .saveAs: "s"
        case .undo, .redo: "z"
        case .find: "f"
        }
    }

    private var shifted: Bool { self == .saveAs || self == .redo }

    var binding: KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(letter), modifiers: shifted ? [.command, .shift] : .command)
    }

    var reference: ShortcutReference {
        let key = String(letter).uppercased()
        return ShortcutReference(title: title, keys: (shifted ? "⇧⌘" : "⌘") + key,
                                 searchKeys: (shifted ? "shift command " : "command ") + key)
    }
}

struct ShortcutReference {
    let title: String
    let keys: String
    var searchKeys = ""

    func matches(_ query: String) -> Bool {
        let compactQuery = query.lowercased().replacingOccurrences(of: "cmd", with: "command")
            .filter { !$0.isWhitespace && $0 != "+" }
        return query.isEmpty || title.localizedCaseInsensitiveContains(query) ||
            (!compactQuery.isEmpty && [keys, searchKeys].contains {
                $0.filter { !$0.isWhitespace }.localizedCaseInsensitiveContains(compactQuery)
            })
    }
}

enum ShortcutGroup: String, CaseIterable {
    case files = "Files & App"
    case reading = "Reading & Navigation"
    case editing = "Editing"
    case annotations = "Annotation Tools"

    var entries: [ShortcutReference] {
        switch self {
        case .files:
            [.init(title: "Settings…", keys: "⌘,", searchKeys: "command ,")] +
                [CommandShortcut.open, .save, .saveAs].map(\.reference)
        case .reading:
            [CommandShortcut.find.reference,
             .init(title: "Scroll or turn pages", keys: "↑ / ↓", searchKeys: "up arrow down arrow")]
        case .editing:
            [CommandShortcut.undo, .redo].map(\.reference)
        case .annotations:
            PDFDrawingTool.allCases.map { .init(title: $0.title, keys: $0.key.uppercased()) }
        }
    }
}
