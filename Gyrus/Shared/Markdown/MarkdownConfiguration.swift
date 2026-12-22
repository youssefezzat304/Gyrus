import Foundation

struct MarkdownTheme: Equatable {
    var bodySize: CGFloat = 13
    var paragraphSpacing: CGFloat = 5
    var codeIndent: CGFloat = 10

    static let standard = MarkdownTheme()
    static let document = MarkdownTheme(bodySize: 16, paragraphSpacing: 8, codeIndent: 14)
}

struct MarkdownConfiguration {
    var theme = MarkdownTheme.standard
    var accessibilityLabel = "Markdown text"
    var autofocus = false
    var textInset = CGSize(width: 2, height: 4)
    var reference: MarkdownReference?
}

struct MarkdownReference {
    let current: Int
    let count: Int
    let source: (Int) -> String
    let open: (URL) -> Bool
}
