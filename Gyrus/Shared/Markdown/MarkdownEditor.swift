import AppKit
import SwiftUI

struct MarkdownEditor: View {
    @Binding var text: String
    var controller: MarkdownEditorController? = nil
    var configuration = MarkdownConfiguration()

    var body: some View {
        if controller?.mode == .reading {
            MarkdownView(content: text, configuration: configuration)
        } else {
            MarkdownTextView(mode: .editable($text, controller, controller?.mode == .source), configuration: configuration)
        }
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
        case editable(Binding<String>, MarkdownEditorController?, Bool)
        case readOnly(String)
    }

    let mode: Mode
    let configuration: MarkdownConfiguration

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = MarkdownInputView.scrollableTextView()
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
        coordinator.renderer.allowsReferences = configuration.reference != nil
        (textView as? MarkdownInputView)?.openReference = configuration.reference?.open
        textView.setAccessibilityLabel(configuration.accessibilityLabel)
        textView.textContainerInset = configuration.textInset
        switch mode {
        case .editable(let draft, let controller, let sourceMode):
            let changed = coordinator.sourceMode != sourceMode
            coordinator.sourceMode = sourceMode
            (textView as? MarkdownInputView)?.editor = controller ?? coordinator.localEditor
            let controller = controller ?? coordinator.localEditor
            let firstEdit = coordinator.draft == nil
            coordinator.draft = draft
            coordinator.renderedMarkdown = nil
            if coordinator.controller !== controller {
                coordinator.detach()
                coordinator.controller = controller
            }
            controller.textView = textView
            textView.isEditable = true
            if textView.string != draft.wrappedValue || themeChanged || firstEdit || changed {
                if textView.string != draft.wrappedValue { textView.string = draft.wrappedValue }
                if firstEdit, let saved = controller.savedSelection, NSMaxRange(saved) <= textView.string.utf16.count {
                    textView.setSelectedRange(saved)
                    textView.scrollRangeToVisible(saved)
                }
                coordinator.renderer.styleDraft(in: textView, sourceMode: sourceMode)
            }
            if firstEdit && (configuration.autofocus || controller.savedSelection != nil) {
                (textView as? MarkdownInputView)?.focusWhenAttached(selection: controller.savedSelection)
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
        let localEditor = MarkdownEditorController()
        var sourceMode = false

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == "gyrus" else { return false }
            _ = (textView as? MarkdownInputView)?.openReference?(url)
            return true
        }

        var draft: Binding<String>?
        var renderedMarkdown: String?
        var renderer = MarkdownRenderer(theme: .standard)
        weak var controller: MarkdownEditorController?
        private var isStyling = false

        func detach() {
            if let view = controller?.textView, view.delegate === self {
                if controller?.mode != .reading { controller?.savedSelection = view.selectedRange() }
                controller?.textView = nil
            }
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
            renderer.styleDraft(in: textView, sourceMode: sourceMode)
        }
    }
}
