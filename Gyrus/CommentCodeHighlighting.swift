import AppKit
import JavaScriptCore

enum CommentCodeHighlighting {
    private static let engine: JSValue? = {
        guard let url = Bundle.main.url(forResource: "prism.min", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              let context = JSContext() else { return nil }
        context.evaluateScript(script)
        // JavaScript string lengths use UTF-16 code units, like NSTextStorage ranges.
        return context.evaluateScript("""
            (function (source, language) {
                const grammar = Prism.languages[language];
                if (!Object.hasOwn(Prism.languages, language) || typeof grammar !== "object") return [];
                const ranges = [];
                let offset = 0;
                function visit(token, kinds) {
                    if (typeof token === "string") {
                        if (token.length && kinds.length) ranges.push([offset, token.length, kinds]);
                        offset += token.length;
                    } else if (Array.isArray(token)) {
                        token.forEach(part => visit(part, kinds));
                    } else {
                        visit(token.content, [token.type].concat(token.alias || [], kinds));
                    }
                }
                visit(Prism.tokenize(source, grammar), []);
                return ranges;
            })
            """)
    }()

    private static let cache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 128
        cache.totalCostLimit = 512_000
        return cache
    }()

    private static let aliases = ["c++": "cpp", "c#": "csharp", "zsh": "bash"]

    static func apply(languageHint: String?, to storage: NSMutableAttributedString, range: NSRange) {
        // Keep synchronous tokenization bounded for large pastes.
        guard (1...16_000).contains(range.length),
              let hint = languageHint?.split(whereSeparator: \.isWhitespace).first?.lowercased() else { return }
        let language = aliases[hint] ?? hint
        let source = (storage.string as NSString).substring(with: range)
        let key = "\(language)\n\(source)" as NSString
        if let styled = cache.object(forKey: key) {
            applyColors(from: styled, to: storage, offset: range.location)
            return
        }

        guard let tokens = engine?.call(withArguments: [source, language])?.toArray() as? [[Any]] else { return }
        let styled = NSMutableAttributedString(string: source)
        for token in tokens {
            guard token.count == 3, let start = token[0] as? Int, let length = token[1] as? Int,
                  start >= 0, length > 0, start <= styled.length, length <= styled.length - start,
                  let kinds = token[2] as? [String],
                  let color = kinds.lazy.compactMap({ color(for: $0) }).first else { continue }
            styled.addAttribute(.foregroundColor, value: color, range: NSRange(location: start, length: length))
        }
        cache.setObject(styled, forKey: key, cost: range.length * 2 + tokens.count * 32)
        applyColors(from: styled, to: storage, offset: range.location)
    }

    private static func applyColors(from styled: NSAttributedString, to storage: NSMutableAttributedString, offset: Int) {
        styled.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: styled.length)) { color, range, _ in
            guard let color else { return }
            storage.addAttribute(.foregroundColor, value: color,
                                 range: NSRange(location: offset + range.location, length: range.length))
        }
    }

    private static let keyword = color(light: 0x7B2BA3, dark: 0xE2AEFF)
    private static let literal = color(light: 0x196239, dark: 0xA6E5B4)
    private static let number = color(light: 0x943E0E, dark: 0xFFC28C)
    private static let symbol = color(light: 0x145D8A, dark: 0x9CD7FF)
    private static let operation = color(light: 0xA02657, dark: 0xFFA8CA)
    private static let comment = color(light: 0x545F71, dark: 0xB9C2D2)

    private static func color(for kind: String) -> NSColor? {
        switch kind {
        case "keyword", "atrule", "important", "selector": keyword
        case "string", "char", "regex", "attr-value", "inserted", "url": literal
        case "number", "boolean", "constant", "unit": number
        case "function", "class-name", "builtin", "property", "tag", "attr-name", "variable": symbol
        case "operator", "entity", "deleted": operation
        case "comment", "prolog", "doctype", "punctuation": comment
        default: nil
        }
    }

    private static func color(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 0xFF) / 255,
                           blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
    }
}
