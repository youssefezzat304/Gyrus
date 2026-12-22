import AppKit

private extension NSAttributedString.Key {
    static let markdownCodeBlock = Self("MarkdownCodeBlock")
}

final class MarkdownRenderer {
    init(theme: MarkdownTheme) { self.theme = theme }

    private struct Span {
        let range: NSRange
        let run: AttributedString.Runs.Run
    }
    private var spans: [Span] = []
    private var markers: [NSRange] = []
    private var fences: [NSRange] = []
    private var decorations: [MarkdownLayoutManager.Decoration] = []
    private var visible = Set<NSRange>()
    private var cachedSource: String?
    private var cachedMode = false
    private var lastSelection: NSRange?

    let theme: MarkdownTheme
    var allowsReferences = false
    private var bodyFont: NSFont { .systemFont(ofSize: theme.bodySize) }
    private static let markdownDelimiters = try? NSRegularExpression(pattern: "[#*_~`>]+")
    private static let blockMarker = try? NSRegularExpression(pattern: #"^[ \t]*(>|[-+*]|\d+[.)])(?=[ \t])"#)

    private func parse(_ markdown: String, includesSource: Bool = false) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full,
                                                              appliesSourcePositionAttributes: includesSource)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
    }

    func styleDraft(in textView: NSTextView, sourceMode: Bool = false) {
        guard let storage = textView.textStorage else { return }
        let source = textView.string
        let text = source as NSString
        let selection = textView.selectedRange()
        let rebuild = cachedSource?.utf8.elementsEqual(source.utf8) != true || cachedMode != sourceMode
        if rebuild {
            cachedSource = source
            cachedMode = sourceMode
            visible.removeAll()
            spans.removeAll(keepingCapacity: true)
            markers.removeAll(keepingCapacity: true)
            fences.removeAll(keepingCapacity: true)
            decorations.removeAll(keepingCapacity: true)
            prepare(source, storage: storage, sourceMode: sourceMode)
        } else if selection == lastSelection { return }
        lastSelection = selection
        let editingLines = text.lineRange(for: selection)
        var state = MarkdownSelection()
        var first = true
        var revealed = IndexSet()
        for span in spans {
            let range = span.range
            guard NSMaxRange(range) >= selection.location, range.location <= NSMaxRange(selection) else { continue }
            let run = span.run
            if selection.length > 0 && NSIntersectionRange(selection, range).length == 0 { continue }
            let line = text.substring(with: text.lineRange(for: range))
            state.include(run, first: first, task: line.range(of: #"^\s*[-+*] +\[[ xX]\]"#, options: .regularExpression) != nil)
            first = false
            if !(run.inlinePresentationIntent ?? []).isEmpty {
                revealed.insert(integersIn: range.location..<(NSMaxRange(range) + 1))
            }
        }
        if let input = textView as? MarkdownInputView, let editor = input.editor {
            if MarkdownLink.at(selection, in: text) != nil { state.active.insert(.link) }
            // Empty items and marker positions can have no parsed text run.
            if first && selection.length == 0 {
                let line = text.substring(with: editingLines).drop(while: { $0 == " " || $0 == "\t" })
                let hashes = line.prefix(while: { $0 == "#" }).count
                if (1...6).contains(hashes), line.dropFirst(hashes).first?.isWhitespace != false {
                    state.heading = hashes
                } else if line.hasPrefix("- [ ] ") || line.lowercased().hasPrefix("- [x] ") {
                    state.active.insert(.tasks)
                } else if let match = Self.blockMarker?.firstMatch(in: String(line), range: NSRange(location: 0, length: line.utf16.count)) {
                    let token = (String(line) as NSString).substring(with: match.range(at: 1))
                    state.active.insert(token == ">" ? .quote : token.count == 1 ? .bullets : .numberedList)
                }
            }
            let snapshot = state
            DispatchQueue.main.async { [weak editor, weak input] in
                guard let editor, editor.textView === input, editor.selection != snapshot else { return }
                editor.selection = snapshot
            }
        }
        let font = sourceMode ? NSFont.monospacedSystemFont(ofSize: theme.bodySize, weight: .regular) : bodyFont
        textView.typingAttributes = [.font: font, .foregroundColor: NSColor.labelColor]
        let layout = textView.layoutManager as? MarkdownLayoutManager
        if sourceMode {
            if rebuild { layout?.decorations = [] }
            return
        }
        func touches(_ range: NSRange) -> Bool {
            NSMaxRange(selection) >= range.location && selection.location <= NSMaxRange(range)
        }
        var next = Set(markers.filter { touches($0) || revealed.contains($0.location) || revealed.contains(NSMaxRange($0)) })
        for fence in fences where NSIntersectionRange(fence, editingLines).length > 0 { next.insert(fence) }
        for item in decorations where touches(item.range) { next.insert(item.range) }
        guard rebuild || next != visible else { return }
        storage.beginEditing()
        let changes = rebuild ? Set(markers + fences + decorations.map(\.range)) : visible.symmetricDifference(next)
        for token in changes {
            let isFence = fences.contains(token)
            if next.contains(token) {
                storage.setAttributes([.font: bodyFont, .foregroundColor: NSColor.secondaryLabelColor], range: token)
            } else if decorations.contains(where: { $0.range == token }) {
                storage.setAttributes([.font: bodyFont, .foregroundColor: NSColor.clear], range: token)
            } else {
                var hidden: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear]
                if isFence {
                    let compact = NSMutableParagraphStyle()
                    compact.maximumLineHeight = 2
                    hidden[.paragraphStyle] = compact
                }
                storage.setAttributes(hidden, range: token)
            }
        }
        visible = next
        layout?.decorations = decorations.filter { !next.contains($0.range) }
        storage.endEditing()
    }

    private func prepare(_ source: String, storage: NSTextStorage, sourceMode: Bool) {
        let parsed = parse(source, includesSource: true)
        let text = source as NSString
        let wholeText = NSRange(location: 0, length: storage.length)
        var parsedText = IndexSet()
        var decoratedLines = Set<Int>()
        storage.beginEditing()
        storage.setAttributes([.font: bodyFont, .foregroundColor: NSColor.labelColor],
                              range: wholeText)
        for run in parsed.runs {
            guard let position = run.markdownSourcePosition,
                  let sourceRange = Range<String.Index>(position, in: source) else { continue }
            let range = NSRange(sourceRange, in: source)
            spans.append(Span(range: range, run: run))
            if sourceMode { continue }
            parsedText.insert(integersIn: range.location..<NSMaxRange(range))
            var styling = attributes(for: run)
            styling.removeValue(forKey: .link)
            storage.addAttributes(styling, range: range)
            let components = run.presentationIntent?.components ?? []
            if let block = components.first, case .codeBlock(let language) = block.kind {
                let code = draftCodeRanges(in: text, range: range, parsedCode: parsed[run.range])
                styleCode(in: storage, range: code.body, block: block.identity, language: language)
                fences.append(contentsOf: code.fences)
            } else {
                let line = text.lineRange(for: NSRange(location: range.location, length: 0))
                guard decoratedLines.insert(line.location).inserted,
                      let match = Self.blockMarker?.firstMatch(in: text.substring(with: line),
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
        if sourceMode {
            storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: theme.bodySize, weight: .regular), range: wholeText)
        } else {
            for match in Self.markdownDelimiters?.matches(in: source, range: wholeText) ?? [] {
                let range = match.range
                guard !parsedText.intersects(integersIn: range.location..<NSMaxRange(range)),
                      !fences.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { continue }
                markers.append(range)
            }
        }
        storage.endEditing()
    }

    func render(_ markdown: String) -> NSAttributedString {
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

    private func draftCodeRanges(in text: NSString, range: NSRange,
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

    private func styleCode(in storage: NSMutableAttributedString, range: NSRange, block: Int, language: String?) {
        guard range.length > 0 else { return }
        storage.addAttribute(.markdownCodeBlock, value: block, range: range)
        MarkdownCodeHighlighter.apply(languageHint: language, to: storage, range: range)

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

    private func prefix(for components: [PresentationIntent.IntentType]) -> String {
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

    private func attributes(for run: AttributedString.Runs.Run) -> [NSAttributedString.Key: Any] {
        let inline = run.inlinePresentationIntent ?? []
        let block = run.presentationIntent?.components.first?.kind
        let size: CGFloat
        var traits: NSFontTraitMask = []
        if case .header(let level) = block {
            size = max(theme.bodySize + 1, theme.bodySize + 11 - CGFloat(level) * 2)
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
        paragraph.paragraphSpacing = theme.paragraphSpacing
        if codeBlock {
            paragraph.firstLineHeadIndent = theme.codeIndent
            paragraph.headIndent = theme.codeIndent
            paragraph.tailIndent = -theme.codeIndent
            paragraph.minimumLineHeight = theme.bodySize + 7
            paragraph.paragraphSpacing = 0
        }
        var result: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ]
        if inline.contains(.strikethrough) { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if inline.contains(.code) && !codeBlock {
            result[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.10)
        }
        if let link = run.link, MarkdownLink.webURL(link.absoluteString) != nil || (allowsReferences && link.scheme == "gyrus" && link.host == "page") {
            result[.link] = link
        }
        return result
    }
}

final class MarkdownLayoutManager: NSLayoutManager {
    var theme = MarkdownTheme.standard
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
            storage.enumerateAttribute(.markdownCodeBlock, in: visible) { block, range, _ in
                guard block != nil else { return }
                // Use both ends of the block even when the scroll view clips some of its lines.
                var fullRange = NSRange()
                storage.attribute(.markdownCodeBlock, at: range.location, longestEffectiveRange: &fullRange, in: document)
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
                    .font: NSFont.systemFont(ofSize: theme.bodySize), .foregroundColor: NSColor.labelColor
                ])
            }
        }
    }
}
