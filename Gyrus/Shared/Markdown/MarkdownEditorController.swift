import AppKit
import Observation

enum MarkdownMode: String, CaseIterable {
    case live = "Live Preview", source = "Source", reading = "Reading"
}

struct MarkdownSelection: Equatable {
    var active = Set<MarkdownCommand>()
    var mixed = Set<MarkdownCommand>()
    var heading = 0
    var inCode: Bool { active.contains(.codeBlock) || mixed.contains(.codeBlock) }
    var paragraph: String {
        let blocks: [(MarkdownCommand, String)] = [(.codeBlock, "Code"), (.tasks, "Tasks"), (.numberedList, "1."), (.bullets, "List"), (.quote, "Quote")]
        if heading < 0 || blocks.contains(where: { mixed.contains($0.0) }) { return "—" }
        if heading > 0 { return "H\(heading)" }
        return blocks.first(where: { active.contains($0.0) })?.1 ?? "Text"
    }

    mutating func include(_ run: AttributedString.Runs.Run, first: Bool, task: Bool) {
        var formats = Set<MarkdownCommand>()
        let inline = run.inlinePresentationIntent ?? []
        if inline.contains(.stronglyEmphasized) { formats.insert(.bold) }
        if inline.contains(.emphasized) { formats.insert(.italic) }
        if inline.contains(.strikethrough) { formats.insert(.strikethrough) }
        if inline.contains(.code) { formats.insert(.inlineCode) }
        if run.link != nil { formats.insert(.link) }
        var level = 0
        for component in run.presentationIntent?.components ?? [] {
            switch component.kind {
            case .header(let value): level = value
            case .unorderedList: formats.insert(task ? .tasks : .bullets)
            case .orderedList: formats.insert(.numberedList)
            case .blockQuote: formats.insert(.quote)
            case .codeBlock: formats.insert(.codeBlock)
            default: break
            }
        }
        if first {
            active = formats
            heading = level
        } else {
            mixed.formUnion(active.symmetricDifference(formats))
            active.formIntersection(formats)
            if heading != level { heading = -1 }
        }
    }
}

struct MarkdownLink: Identifiable {
    let id = UUID()
    let range: NSRange
    var label: String
    var address: String
    var existing = false

    static func webURL(_ address: String) -> URL? {
        guard let url = URL(string: address, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(),
              scheme == "mailto" || (["https", "http"].contains(scheme) && url.host != nil) else { return nil }
        return url
    }

    private static let pattern = try? NSRegularExpression(pattern: #"(?<!!)\[((?:\\.|[^\]\\\n])*)\]\(((?:[^()\s]|\([^()]*\))+)\)"#)
    static func at(_ selection: NSRange, in text: NSString) -> Self? {
        let line = text.lineRange(for: selection)
        guard let match = pattern?.matches(in: text as String, range: line).first(where: {
            $0.range.location <= selection.location && NSMaxRange(selection) <= NSMaxRange($0.range)
        }) else { return nil }
        return Self(range: match.range, label: text.substring(with: match.range(at: 1)),
                    address: text.substring(with: match.range(at: 2)), existing: true)
    }
}

@Observable final class MarkdownEditorController {
    @ObservationIgnored weak var textView: NSTextView?
    var selection = MarkdownSelection()
    var mode: MarkdownMode = .live {
        willSet {
            if newValue == .reading, let textView { savedSelection = textView.selectedRange() }
        }
    }
    var link: MarkdownLink?
    var insertion: MarkdownInsertion?
    @ObservationIgnored var savedSelection: NSRange?


    func apply(_ command: MarkdownCommand) {
        guard let view = textView, view.isEditable, !selection.inCode else { return }
        if view.hasMarkedText() { view.unmarkText() }
        let range = view.selectedRange()
        if command == .codeBlock {
            insertion = .code
            return
        }
        if selection.active.contains(command), unwrap(command, selection: range, in: view.string as NSString) { return }
        if command == .link {
            let source = view.string as NSString
            let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
            link = MarkdownLink.at(range, in: source) ?? MarkdownLink(
                range: range, label: source.substring(with: range),
                address: MarkdownLink.webURL(clipboard) == nil ? "https://" : clipboard)
        } else if let edit = command.edit(view.string, selection: range) {
            replace(edit.range, with: edit.replacement, selection: edit.selection)
        }
    }

    func replace(_ range: NSRange, with value: String, selection: NSRange? = nil) {
        guard let view = textView, view.isEditable, NSMaxRange(range) <= view.string.utf16.count else { return }
        view.window?.makeFirstResponder(view)
        view.insertText(value, replacementRange: range)
        let next = selection ?? NSRange(location: range.location + value.utf16.count, length: 0)
        guard NSMaxRange(next) <= view.string.utf16.count else { return }
        view.setSelectedRange(next)
        view.scrollRangeToVisible(next)
    }

    func insert(_ value: String, block: Bool = true) {
        guard let view = textView else { return }
        let range = view.selectedRange()
        let text = view.string as NSString
        let prefix = block && range.location > 0 && text.character(at: range.location - 1) != 10 ? "\n\n" : ""
        replace(range, with: prefix + value + (block ? "\n\n" : ""))
    }

    func insertCode(language: String) {
        guard let view = textView, let edit = MarkdownCommand.codeBlock.edit(view.string, selection: view.selectedRange()) else { return }
        let source = edit.replacement as NSString
        let newline = edit.selection.location - edit.range.location - 1
        replace(edit.range, with: source.replacingCharacters(in: NSRange(location: newline, length: 0), with: language),
                selection: NSRange(location: edit.selection.location + language.utf16.count, length: edit.selection.length))
    }

    private func unwrap(_ command: MarkdownCommand, selection: NSRange, in text: NSString) -> Bool {
        let candidates: [String]
        switch command {
        case .bold: candidates = ["**", "__"]
        case .italic: candidates = ["*", "_"]
        case .inlineCode: candidates = ["`"]
        case .strikethrough: candidates = ["~~"]
        default: return false
        }
        let line = text.lineRange(for: selection)
        for marker in candidates {
            let left = text.range(of: marker, options: .backwards, range: NSRange(location: line.location, length: selection.location - line.location))
            let right = text.range(of: marker, range: NSRange(location: NSMaxRange(selection), length: NSMaxRange(line) - NSMaxRange(selection)))
            guard left.location != NSNotFound, right.location != NSNotFound else { continue }
            let inner = NSRange(location: NSMaxRange(left), length: right.location - NSMaxRange(left))
            replace(NSUnionRange(left, right), with: text.substring(with: inner),
                    selection: NSRange(location: selection.location - left.length, length: selection.length))
            return true
        }
        return false
    }

    func clearFormatting() {
        guard !selection.inCode, let view = textView else { return }
        let range = view.selectedRange()
        let text = view.string as NSString
        if range.length > 0, text.lineRange(for: range) != range,
           !text.substring(with: range).contains("\n") {
            if let link = MarkdownLink.at(range, in: text) {
                replace(link.range, with: link.label)
                return
            }
            var expanded = range
            for marker in ["**", "__", "~~", "*", "_", "`"] {
                let length = marker.utf16.count
                guard expanded.location >= length, NSMaxRange(expanded) + length <= text.length,
                      text.substring(with: NSRange(location: expanded.location - length, length: length)) == marker,
                      text.substring(with: NSRange(location: NSMaxRange(expanded), length: length)) == marker else { continue }
                expanded = NSRange(location: expanded.location - length, length: expanded.length + length * 2)
            }
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            if let parsed = try? AttributedString(markdown: text.substring(with: expanded), options: options) {
                let plain = String(parsed.characters)
                replace(expanded, with: plain, selection: NSRange(location: expanded.location, length: plain.utf16.count))
            }
            return
        }
        transformLines { line in
            let body = line.replacingOccurrences(of: #"^([ \t]*)(?:(?:#{1,6}|>|[-+*]|\d+[.)])\s+(?:\[[ xX]\]\s+)?)+"#, with: "$1", options: .regularExpression)
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            guard let parsed = try? AttributedString(markdown: body, options: options) else { return body }
            return String(parsed.characters)
        }
    }

    func heading(_ level: Int) {
        guard !selection.inCode else { return }
        transformLines { line in
            let body = line.replacingOccurrences(of: #"^(?:#{1,6}|>|[-+*]|\d+[.)])(?:[ \t]+(?:\[[ xX]\][ \t]+)?|$)"#, with: "", options: .regularExpression)
            return level == 0 ? body : String(repeating: "#", count: level) + " " + body
        }
    }

    func transformLines(_ transform: (String) -> String) {
        guard let view = textView else { return }
        let text = view.string as NSString
        let selected = view.selectedRange()
        var range = text.lineRange(for: selected)
        while range.length > 0 && [10, 13].contains(text.character(at: NSMaxRange(range) - 1)) { range.length -= 1 }
        let source = text.substring(with: range)
        let result = source.components(separatedBy: "\n").map(transform).joined(separator: "\n")
        let length = result.utf16.count
        let offset = max(0, min(length, selected.location - range.location + length - range.length))
        replace(range, with: result, selection: selected.length == 0
                ? NSRange(location: range.location + offset, length: 0)
                : NSRange(location: range.location, length: length))
    }
}
