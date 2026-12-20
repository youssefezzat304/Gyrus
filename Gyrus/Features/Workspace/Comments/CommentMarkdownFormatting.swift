import AppKit

/// Formatting commands edit the Markdown source in the native text editor, so their changes
/// participate in text undo and remain part of the uncommitted comment draft.
enum CommentMarkdownCommand: String, CaseIterable, Identifiable {
    case bold, italic, strikethrough, heading, bullets, numberedList, quote, inlineCode, codeBlock, link

    var id: Self { self }

    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .strikethrough: "Strikethrough"
        case .heading: "Heading"
        case .bullets: "Bulleted List"
        case .numberedList: "Numbered List"
        case .quote: "Block Quote"
        case .inlineCode: "Inline Code"
        case .codeBlock: "Code Block"
        case .link: "Link"
        }
    }

    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .strikethrough: "strikethrough"
        case .heading: "textformat.size"
        case .bullets: "list.bullet"
        case .numberedList: "list.number"
        case .quote: "text.quote"
        case .inlineCode: "chevron.left.forwardslash.chevron.right"
        case .codeBlock: "curlybraces"
        case .link: "link"
        }
    }

    struct Edit {
        let range: NSRange
        let replacement: String
        let selection: NSRange
    }

    func edit(_ source: String, selection: NSRange) -> Edit? {
        let text = source as NSString
        guard selection.location <= text.length, selection.length <= text.length - selection.location else { return nil }
        switch self {
        case .bold: return wrap("**", in: text, selection: selection)
        case .italic: return wrap("*", in: text, selection: selection)
        case .strikethrough: return wrap("~~", in: text, selection: selection)
        case .inlineCode: return wrap("`", in: text, selection: selection)
        case .heading, .bullets, .numberedList, .quote:
            return formatLines(in: text, selection: selection)
        case .codeBlock:
            let selected = text.substring(with: selection)
            let longestBackticks = selected.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
            let fence = String(repeating: "`", count: max(3, longestBackticks + 1))
            let prefix = (selection.location > 0 && !isLineBreak(text.character(at: selection.location - 1)) ? "\n" : "") + fence + "\n"
            let suffix = (selected.last?.isNewline == true ? "" : "\n") + fence
                + (NSMaxRange(selection) < text.length && !isLineBreak(text.character(at: NSMaxRange(selection))) ? "\n" : "")
            return Edit(range: selection, replacement: prefix + selected + suffix,
                        selection: NSRange(location: selection.location + prefix.utf16.count, length: selection.length))
        case .link:
            let label = selection.length == 0 ? "link" : text.substring(with: selection)
            let replacement = "[\(label)](https://)"
            let nextSelection = selection.length == 0
                ? NSRange(location: selection.location + 1, length: label.utf16.count)
                : NSRange(location: selection.location + label.utf16.count + 3, length: "https://".utf16.count)
            return Edit(range: selection, replacement: replacement, selection: nextSelection)
        }
    }

    private func isLineBreak(_ character: unichar) -> Bool { character == 10 || character == 13 }

    private func wrap(_ marker: String, in text: NSString, selection: NSRange) -> Edit {
        let length = marker.utf16.count
        let selected = text.substring(with: selection)
        if marker != "`", selection.length > 0 {
            let leading = selected.prefix(while: \.isWhitespace).utf16.count
            let trailing = String(selected.reversed().prefix(while: \.isWhitespace)).utf16.count
            if leading + trailing > 0, leading + trailing < selection.length {
                return wrap(marker, in: text, selection: NSRange(location: selection.location + leading, length: selection.length - leading - trailing))
            }
        }
        // A single asterisk should toggle italic without removing half of a bold pair.
        func canRemove(_ opening: Int, _ closing: Int) -> Bool {
            marker != "*" || (opening % 2 == 1 && closing % 2 == 1)
        }
        if selection.length >= length * 2, selected.hasPrefix(marker), selected.hasSuffix(marker),
           canRemove(selected.prefix { $0 == "*" }.count, selected.reversed().prefix { $0 == "*" }.count) {
            let content = (selected as NSString).substring(with: NSRange(location: length, length: selection.length - 2 * length))
            return Edit(range: selection, replacement: content,
                        selection: NSRange(location: selection.location, length: content.utf16.count))
        }
        if selection.location >= length, text.length - NSMaxRange(selection) >= length,
           text.substring(with: NSRange(location: selection.location - length, length: length)) == marker,
           text.substring(with: NSRange(location: NSMaxRange(selection), length: length)) == marker,
           canRemove(text.substring(to: selection.location).reversed().prefix { $0 == "*" }.count,
                     text.substring(from: NSMaxRange(selection)).prefix { $0 == "*" }.count) {
            let range = NSRange(location: selection.location - length, length: selection.length + 2 * length)
            return Edit(range: range, replacement: selected,
                        selection: NSRange(location: range.location, length: selection.length))
        }
        return Edit(range: selection, replacement: marker + selected + marker,
                    selection: NSRange(location: selection.location + length, length: selection.length))
    }

    private var lineMarker: String {
        switch self {
        case .heading: #"^#{1,6}[ \t]+"#
        case .bullets: #"^[-+*][ \t]+"#
        case .numberedList: #"^\d+[.)][ \t]+"#
        case .quote: #"^>[ \t]?"#
        default: ""
        }
    }

    private func linePrefix(_ ordinal: Int) -> String {
        switch self {
        case .heading: "## "
        case .bullets: "- "
        case .numberedList: "\(ordinal). "
        case .quote: "> "
        default: ""
        }
    }

    private func formatLines(in text: NSString, selection: NSRange) -> Edit {
        let first = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let last = text.lineRange(for: NSRange(location: selection.length > 0 ? NSMaxRange(selection) - 1 : selection.location, length: 0))
        let range = NSUnionRange(first, last)
        struct Line {
            let indentation: String
            let body: String
            let marker: String
            let ending: String
            let alreadyFormatted: Bool
        }
        var lines: [Line] = []
        var position = range.location
        repeat {
            var start = 0, end = 0, contentEnd = 0
            text.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: position, length: 0))
            let content = text.substring(with: NSRange(location: start, length: contentEnd - start))
            let indentation = String(content.prefix { $0 == " " || $0 == "\t" })
            let body = String(content.dropFirst(indentation.count))
            let existing = body.range(of: lineMarker, options: .regularExpression)
            let markerRange = existing ?? ((self == .bullets || self == .numberedList)
                ? body.range(of: #"^(?:[-+*]|\d+[.)])[ \t]+"#, options: .regularExpression) : nil)
            let marker = markerRange.map { String(body[$0]) } ?? ""
            let remainder = markerRange.map { String(body[$0.upperBound...]) } ?? body
            let ending = text.substring(with: NSRange(location: contentEnd, length: end - contentEnd))
            lines.append(Line(indentation: indentation, body: remainder, marker: marker, ending: ending, alreadyFormatted: existing != nil))
            position = end
        } while position < NSMaxRange(range)

        let remove = lines.allSatisfy(\.alreadyFormatted)
        let replacement = lines.enumerated().map { index, line in
            line.indentation + (remove ? "" : linePrefix(index + 1)) + line.body + line.ending
        }.joined()
        let nextSelection: NSRange
        if selection.length == 0, let line = lines.first {
            let indent = line.indentation.utf16.count
            let oldMarker = line.marker.utf16.count
            let newMarker = remove ? 0 : linePrefix(1).utf16.count
            let column = selection.location - range.location
            let nextColumn = column < indent ? column : indent + newMarker + max(0, column - indent - oldMarker)
            nextSelection = NSRange(location: range.location + nextColumn, length: 0)
        } else {
            nextSelection = NSRange(location: range.location, length: replacement.utf16.count - (lines.last?.ending.utf16.count ?? 0))
        }
        return Edit(range: range, replacement: replacement, selection: nextSelection)
    }
}

final class CommentMarkdownEditor {
    weak var textView: NSTextView?

    func apply(_ command: CommentMarkdownCommand) {
        guard let textView, textView.isEditable else { return }
        if textView.hasMarkedText() { textView.unmarkText() }
        guard let edit = command.edit(textView.string, selection: textView.selectedRange()) else { return }
        textView.window?.makeFirstResponder(textView)
        textView.insertText(edit.replacement, replacementRange: edit.range)
        guard NSMaxRange(edit.selection) <= (textView.string as NSString).length else { return }
        textView.setSelectedRange(edit.selection)
        textView.scrollRangeToVisible(edit.selection)
    }
}
