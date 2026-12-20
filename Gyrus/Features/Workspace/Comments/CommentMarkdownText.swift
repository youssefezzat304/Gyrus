import AppKit
import SwiftUI

private extension NSAttributedString.Key {
    static let commentCodeBlock = Self("GyrusCommentCodeBlock")
}

struct CommentMarkdownText: NSViewRepresentable {
    enum Mode {
        case draft(Binding<String>)
        case note(String)
    }

    let mode: Mode
    var editor: CommentMarkdownEditor? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay
        if let textView = scroll.documentView as? NSTextView {
            textView.textContainer?.replaceLayoutManager(CommentMarkdownLayout())
            textView.drawsBackground = false
            textView.textContainerInset = NSSize(width: 2, height: 4)
            textView.textContainer?.lineFragmentPadding = 0
            textView.isRichText = false
            textView.allowsUndo = true
            textView.delegate = context.coordinator
            textView.setAccessibilityLabel("Comment text")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        switch mode {
        case .draft(let draft):
            context.coordinator.draft = draft
            editor?.textView = textView
            textView.isEditable = true
            if textView.string != draft.wrappedValue {
                textView.string = draft.wrappedValue
                CommentMarkdown.styleDraft(in: textView)
            }
            if !context.coordinator.hasRequestedFocus {
                context.coordinator.hasRequestedFocus = true
                DispatchQueue.main.async { [weak textView] in
                    guard let textView else { return }
                    textView.window?.makeFirstResponder(textView)
                }
            }
        case .note(let markdown):
            context.coordinator.draft = nil
            if editor?.textView === textView { editor?.textView = nil }
            textView.isEditable = false
            if context.coordinator.renderedMarkdown != markdown {
                context.coordinator.renderedMarkdown = markdown
                textView.textStorage?.setAttributedString(CommentMarkdown.render(markdown))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var draft: Binding<String>?
        var renderedMarkdown: String?
        var hasRequestedFocus = false
        private var isStyling = false

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView, let draft else { return }
            draft.wrappedValue = textView.string
            style(textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard draft != nil, let textView = notification.object as? NSTextView else { return }
            style(textView)
        }

        private func style(_ textView: NSTextView) {
            guard !isStyling, !textView.hasMarkedText() else { return }
            isStyling = true
            defer { isStyling = false }
            CommentMarkdown.styleDraft(in: textView)
        }
    }
}

enum CommentMarkdown {
    private static let bodyFont = NSFont.systemFont(ofSize: 13)
    private static let markdownDelimiters = try? NSRegularExpression(pattern: "[#*_~`>]+")
    private static let blockMarker = try? NSRegularExpression(pattern: #"^[ \t]*(>|[-+*]|\d+[.)])(?=[ \t])"#)
    private static let codeIndent: CGFloat = 10

    private static func parse(_ markdown: String, includesSource: Bool = false) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full,
                                                              appliesSourcePositionAttributes: includesSource)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
    }

    static func styleDraft(in textView: NSTextView) {
        guard let storage = textView.textStorage else { return }
        let source = textView.string
        let text = source as NSString
        let parsed = parse(source, includesSource: true)
        let wholeText = NSRange(location: 0, length: storage.length)
        let selection = textView.selectedRange()
        let editingLines = text.lineRange(for: selection)
        var parsedText = IndexSet()
        var decorations: [CommentMarkdownLayout.Decoration] = []
        var decoratedLines = Set<Int>()
        storage.beginEditing()
        storage.setAttributes([.font: bodyFont, .foregroundColor: NSColor.labelColor],
                              range: wholeText)
        for run in parsed.runs {
            guard let position = run.markdownSourcePosition,
                  let sourceRange = Range<String.Index>(position, in: source) else { continue }
            let range = NSRange(sourceRange, in: source)
            parsedText.insert(integersIn: range.location..<NSMaxRange(range))
            var styling = attributes(for: run)
            styling.removeValue(forKey: .link)
            storage.addAttributes(styling, range: range)
            let components = run.presentationIntent?.components ?? []
            if let block = components.first, case .codeBlock(let language) = block.kind {
                let code = draftCodeRanges(in: text, range: range, parsedCode: parsed[run.range])
                styleCode(in: storage, range: code.body, block: block.identity, language: language)
                for fence in code.fences {
                    if NSIntersectionRange(fence, editingLines).length > 0,
                       !(selection.length == 0 && selection.location == NSMaxRange(fence)) {
                        storage.setAttributes([.font: bodyFont, .foregroundColor: NSColor.secondaryLabelColor],
                                              range: fence)
                        continue
                    }
                    let compact = NSMutableParagraphStyle()
                    compact.maximumLineHeight = 2
                    storage.setAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear,
                                           .paragraphStyle: compact], range: fence)
                }
            } else {
                let line = text.lineRange(for: NSRange(location: range.location, length: 0))
                guard NSIntersectionRange(line, editingLines).length == 0,
                      decoratedLines.insert(line.location).inserted,
                      let match = blockMarker?.firstMatch(in: text.substring(with: line),
                                                          range: NSRange(location: 0, length: line.length))
                else { continue }
                let local = match.range(at: 1)
                let token = NSRange(location: line.location + local.location, length: local.length)
                let marker = text.substring(with: token)
                let isQuote = components.contains { if case .blockQuote = $0.kind { true } else { false } }
                let isBullet = components.contains { if case .unorderedList = $0.kind { true } else { false } }
                if (marker == ">" && isQuote) || (["-", "+", "*"].contains(marker) && isBullet) {
                    storage.addAttribute(.foregroundColor, value: NSColor.clear, range: token)
                    parsedText.insert(integersIn: token.location..<NSMaxRange(token))
                    decorations.append(.init(range: token, quote: marker == ">"))
                }
            }
        }
        // Keep delimiters visible in the lines being edited so their Markdown can be changed.
        for marker in markdownDelimiters?.matches(in: source, range: wholeText) ?? [] {
            let range = marker.range
            guard NSIntersectionRange(range, editingLines).length == 0,
                  !parsedText.intersects(integersIn: range.location..<NSMaxRange(range)) else { continue }
            storage.addAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear],
                                  range: range)
        }
        storage.endEditing()
        (textView.layoutManager as? CommentMarkdownLayout)?.decorations = decorations
        textView.needsDisplay = true
        textView.typingAttributes = [.font: bodyFont, .foregroundColor: NSColor.labelColor]
    }

    static func render(_ markdown: String) -> NSAttributedString {
        let parsed = parse(markdown)
        let result = NSMutableAttributedString(string: "")
        var previousBlock: Int?
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let block = components.first?.identity
            let styling = attributes(for: run)
            if block != previousBlock {
                if result.length > 0, !result.string.hasSuffix("\n") {
                    result.append(NSAttributedString(string: "\n"))
                }
                result.append(NSAttributedString(string: prefix(for: components), attributes: styling))
                previousBlock = block
            }
            let start = result.length
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: styling))
            if let block = components.first, case .codeBlock(let language) = block.kind {
                styleCode(in: result, range: NSRange(location: start, length: result.length - start),
                          block: block.identity, language: language)
            }
        }
        return result
    }

    private static func draftCodeRanges(in text: NSString, range: NSRange,
                                        parsedCode: AttributedSubstring) -> (body: NSRange, fences: [NSRange]) {
        let first = text.lineRange(for: NSRange(location: range.location, length: 0))
        let opening = text.substring(with: NSIntersectionRange(first, range))
        guard opening.hasPrefix("```") || opening.hasPrefix("~~~") else { return (range, []) }

        let start = min(NSMaxRange(first), NSMaxRange(range))
        let last = text.lineRange(for: NSRange(location: NSMaxRange(range) - 1, length: 0))
        guard last.location >= start else { return (NSRange(location: start, length: 0), [first]) }

        // Foundation excludes the closing fence from its code text, but includes it in the source range.
        // Comparing line counts also handles longer fences and fences nested in lists or quotes.
        let precedingBody = NSRange(location: start, length: last.location - start)
        let previousLineCount = text.substring(with: precedingBody).filter(\.isNewline).count
        let parsedLineCount = parsedCode.characters.filter(\.isNewline).count
        if previousLineCount == parsedLineCount { return (precedingBody, [first, last]) }

        return (NSRange(location: start, length: NSMaxRange(range) - start), [first])
    }

    private static func styleCode(in storage: NSMutableAttributedString, range: NSRange, block: Int, language: String?) {
        guard range.length > 0 else { return }
        storage.addAttribute(.commentCodeBlock, value: block, range: range)
        CommentCodeHighlighting.apply(languageHint: language, to: storage, range: range)

        let text = storage.string as NSString
        let lastCharacter = NSMaxRange(range) - 1
        for (location, isTop) in [(range.location, true), (lastCharacter, false)] {
            let paragraph = text.paragraphRange(for: NSRange(location: location, length: 0))
            guard let style = storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle,
                  let padded = style.mutableCopy() as? NSMutableParagraphStyle else { continue }
            if isTop {
                padded.paragraphSpacingBefore = 8
            } else {
                padded.paragraphSpacing = 8
            }
            storage.addAttribute(.paragraphStyle, value: padded, range: NSIntersectionRange(paragraph, range))
        }
    }

    private static func prefix(for components: [PresentationIntent.IntentType]) -> String {
        let quote = components.contains { if case .blockQuote = $0.kind { true } else { false } }
        for (index, component) in components.enumerated() {
            guard case .listItem(let ordinal) = component.kind,
                  let list = components.dropFirst(index + 1).first else { continue }
            let indent = String(repeating: "    ", count: components.filter {
                if case .listItem = $0.kind { true } else { false }
            }.count - 1)
            if case .orderedList = list.kind { return indent + "\(ordinal).  " }
            return indent + "•  "
        }
        return quote ? "│  " : ""
    }

    private static func attributes(for run: AttributedString.Runs.Run) -> [NSAttributedString.Key: Any] {
        let inline = run.inlinePresentationIntent ?? []
        let block = run.presentationIntent?.components.first?.kind
        let size: CGFloat
        var traits: NSFontTraitMask = []
        if case .header(let level) = block {
            size = max(14, 24 - CGFloat(level) * 2)
            traits.insert(.boldFontMask)
        } else {
            size = bodyFont.pointSize
        }
        if inline.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
        if inline.contains(.emphasized) { traits.insert(.italicFontMask) }
        let codeBlock: Bool
        if case .codeBlock = block { codeBlock = true } else { codeBlock = false }
        let baseFont = inline.contains(.code) || codeBlock ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            : NSFont.systemFont(ofSize: size)
        let font = NSFontManager.shared.convert(baseFont, toHaveTrait: traits)
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 5
        if codeBlock {
            paragraph.firstLineHeadIndent = codeIndent
            paragraph.headIndent = codeIndent
            paragraph.tailIndent = -codeIndent
            paragraph.minimumLineHeight = 20
            paragraph.paragraphSpacing = 0
        }
        var result: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ]
        if inline.contains(.strikethrough) { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if inline.contains(.code) && !codeBlock {
            result[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.10)
        }
        if let link = run.link, ["http", "https", "mailto"].contains(link.scheme?.lowercased() ?? "") {
            result[.link] = link
        }
        return result
    }
}

private final class CommentMarkdownLayout: NSLayoutManager {
    struct Decoration {
        let range: NSRange
        let quote: Bool
    }

    var decorations: [Decoration] = []

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, let container = textContainers.first {
            let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let document = NSRange(location: 0, length: storage.length)
            NSColor.textBackgroundColor.withAlphaComponent(0.55).setFill()
            storage.enumerateAttribute(.commentCodeBlock, in: visible) { block, range, _ in
                guard block != nil else { return }
                // Use both ends of the block even when the scroll view clips some of its lines.
                var fullRange = NSRange()
                storage.attribute(.commentCodeBlock, at: range.location, longestEffectiveRange: &fullRange, in: document)
                let glyphs = glyphRange(forCharacterRange: fullRange, actualCharacterRange: nil)
                guard glyphs.length > 0 else { return }
                let first = lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                let last = lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
                let rect = CGRect(x: origin.x, y: origin.y + first.minY, width: container.size.width,
                                  height: last.maxY - first.minY).insetBy(dx: 0, dy: 1)
                NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
            }
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard let container = textContainers.first else { return }
        let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        for marker in decorations where NSIntersectionRange(visible, marker.range).length > 0 {
            let glyphs = glyphRange(forCharacterRange: marker.range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            let rect = boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
            if marker.quote {
                NSColor.secondaryLabelColor.setFill()
                let bar = CGRect(x: rect.minX + 1, y: rect.minY + 1, width: 2, height: max(1, rect.height - 2))
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
            } else {
                ("•" as NSString).draw(at: rect.origin, withAttributes: [
                    .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor
                ])
            }
        }
    }
}
