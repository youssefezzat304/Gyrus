import AppKit
import Observation

enum MarkdownMode: String, CaseIterable {
    case live = "Live Preview", source = "Source", reading = "Reading"
}

struct MarkdownSelection: Equatable {
    var active = Set<MarkdownCommand>()
    var mixed = Set<MarkdownCommand>()
    var heading = 0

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
    var mode: MarkdownMode = .live
    var link: MarkdownLink?

    func apply(_ command: MarkdownCommand) {
        guard let view = textView, view.isEditable else { return }
        if view.hasMarkedText() { view.unmarkText() }
        let range = view.selectedRange()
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

    func heading(_ level: Int) {
        transformLines { line in
            let body = line.replacingOccurrences(of: #"^#{1,6}(?:[ \t]+|$)"#, with: "", options: .regularExpression)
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
