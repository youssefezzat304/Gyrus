import AppKit

final class MarkdownInputView: NSTextView {
    weak var editor: MarkdownEditorController?
    var openReference: ((URL) -> Bool)?

    private var pendingFocus: (() -> Void)?

    func focusWhenAttached(selection: NSRange?) {
        pendingFocus = { [weak self] in
            guard let self, isEditable, let window else { return }
            window.makeFirstResponder(self)
            if let selection, NSMaxRange(selection) <= string.utf16.count {
                setSelectedRange(selection)
                scrollRangeToVisible(selection)
            }
        }
        if window != nil { requestFocus() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { requestFocus() }
    }

    private func requestFocus() {
        guard let pendingFocus else { return }
        self.pendingFocus = nil
        DispatchQueue.main.async { pendingFocus() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isEditable, window?.firstResponder === self, let editor,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == [.command, .option], let number = Int(key), (0...6).contains(number) {
            editor.heading(number)
            return true
        }
        let commands: [String: MarkdownCommand] = ["b": .bold, "i": .italic, "k": .link, "e": .inlineCode]
        if flags == .command, let command = commands[key] {
            editor.apply(command)
            return true
        }
        let shifted: [String: MarkdownCommand] = ["x": .strikethrough, "8": .bullets, "7": .numberedList, ".": .quote]
        if flags == [.command, .shift], let base = event.characters(byApplyingModifiers: []),
           let command = shifted[base.lowercased()] {
            editor.apply(command)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if isEditable, event.modifierFlags.contains(.command),
           let link = MarkdownLink.at(NSRange(location: characterIndexForInsertion(at: convert(event.locationInWindow, from: nil)), length: 0),
                                      in: string as NSString), let url = URL(string: link.address) {
            if openReference?(url) == true { return }
            if let safe = MarkdownLink.webURL(link.address) { NSWorkspace.shared.open(safe); return }
        }
        super.mouseDown(with: event)
    }

    override func paste(_ sender: Any?) {
        let range = selectedRange()
        if isEditable, range.length > 0, let editor,
           let address = NSPasteboard.general.string(forType: .string), MarkdownLink.webURL(address) != nil {
            editor.replace(range, with: "[\((string as NSString).substring(with: range))](\(address))")
        } else { super.paste(sender) }
    }

    private var linePrefix: String {
        let text = string as NSString
        let location = selectedRange().location
        let start = text.lineRange(for: NSRange(location: location, length: 0)).location
        return text.substring(with: NSRange(location: start, length: location - start))
    }

    override func insertText(_ value: Any, replacementRange range: NSRange) {
        if isEditable, !hasMarkedText(), selectedRange().length == 0, range.location == NSNotFound || range == selectedRange(),
           let key = value as? String, let editor, !editor.selection.active.contains(.codeBlock) {
            let end = selectedRange().location
            if key == " ", linePrefix == "[]" {
                editor.replace(NSRange(location: end - 2, length: 2), with: "- [ ] ")
                return
            }
            if key == "`", linePrefix == "``" {
                editor.replace(NSRange(location: end, length: 0), with: "`\n\n```",
                               selection: NSRange(location: end + 2, length: 0))
                return
            }
        }
        super.insertText(value, replacementRange: range)
    }

    private static let list = try? NSRegularExpression(pattern: #"^([ \t]*)(?:([-+*])(?: +\[[ xX]\])?|(\d{1,9})([.)]))[ \t]+"#)

    override func doCommand(by selector: Selector) {
        guard isEditable, !hasMarkedText(), let editor, !editor.selection.active.contains(.codeBlock) else {
            super.doCommand(by: selector)
            return
        }
        let text = string as NSString
        let selected = selectedRange()
        let line = text.substring(with: text.lineRange(for: NSRange(location: selected.location, length: 0))) as NSString
        guard let match = Self.list?.firstMatch(in: line as String, range: NSRange(location: 0, length: line.length)) else {
            super.doCommand(by: selector)
            return
        }
        switch selector {
        case #selector(insertTab(_:)): editor.transformLines { "    " + $0 }
        case #selector(insertBacktab(_:)):
            editor.transformLines { $0.replacingOccurrences(of: #"^(?: {1,4}|\t)"#, with: "", options: .regularExpression) }
        case #selector(insertNewline(_:)) where selected.length == 0 && linePrefix.utf16.count >= match.range.length:
            var marker = line.substring(with: match.range)
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == marker.trimmingCharacters(in: .whitespaces) {
                editor.replace(NSRange(location: selected.location - linePrefix.utf16.count, length: match.range.length), with: "")
                return
            }
            let digits = match.range(at: 3)
            if digits.location != NSNotFound, let number = Int(line.substring(with: digits)) {
                marker = (marker as NSString).replacingCharacters(in: digits, with: String(number + 1))
            }
            editor.replace(selected, with: "\n" + marker.replacingOccurrences(of: "[x]", with: "[ ]", options: .caseInsensitive))
        default: super.doCommand(by: selector)
        }
    }
}
