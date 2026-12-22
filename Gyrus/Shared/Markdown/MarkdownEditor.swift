import AppKit
import SwiftUI

struct MarkdownEditor: View {
    @Binding var text: String
    var controller: MarkdownEditorController? = nil
    var configuration = MarkdownConfiguration()

    var body: some View {
        MarkdownTextView(mode: .editable($text, controller), configuration: configuration)
    }
}

struct MarkdownView: View {
    let content: String
    var configuration = MarkdownConfiguration()

    var body: some View {
        MarkdownTextView(mode: .readOnly(content), configuration: configuration)
    }
}

private struct MarkdownTextView: NSViewRepresentable {
    enum Mode {
        case editable(Binding<String>, MarkdownEditorController?)
        case readOnly(String)
    }

    let mode: Mode
    let configuration: MarkdownConfiguration

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay
        if let textView = scroll.documentView as? NSTextView {
            textView.textContainer?.replaceLayoutManager(MarkdownLayoutManager())
            textView.drawsBackground = false
            textView.textContainer?.lineFragmentPadding = 0
            textView.isRichText = false
            textView.allowsUndo = true
            textView.delegate = context.coordinator
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        let themeChanged = coordinator.renderer.theme != configuration.theme
        if themeChanged {
            coordinator.renderer = MarkdownRenderer(theme: configuration.theme)
            (textView.layoutManager as? MarkdownLayoutManager)?.theme = configuration.theme
        }
        textView.setAccessibilityLabel(configuration.accessibilityLabel)
        textView.textContainerInset = configuration.textInset
        switch mode {
        case .editable(let draft, let controller):
            let firstEdit = coordinator.draft == nil
            coordinator.draft = draft
            coordinator.renderedMarkdown = nil
            if coordinator.controller !== controller {
                coordinator.detach()
                coordinator.controller = controller
            }
            controller?.textView = textView
            textView.isEditable = true
            if textView.string != draft.wrappedValue || themeChanged || firstEdit {
                if textView.string != draft.wrappedValue { textView.string = draft.wrappedValue }
                coordinator.renderer.styleDraft(in: textView)
            }
            if configuration.autofocus && firstEdit {
                DispatchQueue.main.async { [weak textView] in
                    guard let textView else { return }
                    textView.window?.makeFirstResponder(textView)
                }
            }
        case .readOnly(let content):
            coordinator.detach()
            coordinator.draft = nil
            textView.isEditable = false
            if themeChanged || coordinator.renderedMarkdown != content {
                coordinator.renderedMarkdown = content
                textView.textStorage?.setAttributedString(coordinator.renderer.render(content))
            }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var draft: Binding<String>?
        var renderedMarkdown: String?
        var renderer = MarkdownRenderer(theme: .standard)
        weak var controller: MarkdownEditorController?
        private var isStyling = false

        func detach() {
            if controller?.textView?.delegate === self { controller?.textView = nil }
            controller = nil
        }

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
            renderer.styleDraft(in: textView)
        }
    }
}
