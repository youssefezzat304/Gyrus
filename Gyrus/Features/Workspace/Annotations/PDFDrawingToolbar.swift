import SwiftUI

struct PDFDrawingToolbar: View {
    let session: PDFDrawingSession
    let duplicate: () -> Void
    let delete: () -> Void
    let addComment: () -> Void
    let isDisabled: Bool
    var body: some View {
        HStack(spacing: 2) {
            ForEach(PDFDrawingTool.allCases, id: \.self) { tool in
                if [.pen, .text, .eraser].contains(tool) {
                    separator
                }
                ReaderButton(tool.title, symbol: tool.symbol, isSelected: session.tool == tool,
                             selectionColor: Color(nsColor: .systemTeal)) {
                    session.choose(tool)
                }
                .help(tool == .line ? "Line (L) · Drag a segment, or click vertices and press Return" :
                      "\(tool.title) (\(tool.key.uppercased()))")
            }
            separator
            Menu {
                Toggle("Keep Tool Active", isOn: Binding(get: { session.keepTool }, set: { session.keepTool = $0 }))
                if !session.selection.isEmpty {
                    Divider()
                    Button("Duplicate", action: duplicate)
                    Button("Delete", role: .destructive, action: delete)
                    if session.selection.count == 1 { Button("Comment on Annotation", action: addComment) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 30, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("Annotation Actions")
            .help("Annotation Actions")
        }
        .disabled(isDisabled)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Annotation tools")
    }

    private var separator: some View {
        Divider().frame(height: 20).padding(.horizontal, 2)
    }

}

struct PDFDrawingTextEditor: View {
    let edit: PDFDrawingSession.TextEdit
    let frame: CGRect
    let scale: CGFloat
    let cancel: () -> Void
    let save: (String) -> Void
    @Binding var text: String

    var body: some View {
        let note = edit.drawing.kind == .note
        let textBounds = edit.drawing.noteTextLayoutBounds(for: text)
        let size = note ? textBounds.size : edit.drawing.inlineTextSize(text, growsHorizontally: edit.isNew)
        let width = max(1, size.width * scale)
        let height = max(1, size.height * scale)
        let insetX = note ? (textBounds.minX - edit.drawing.bounds.minX) * scale : 0
        let insetY = note ? (edit.drawing.bounds.maxY - textBounds.maxY) * scale : 0
        InlineDrawingInput(text: $text, style: edit.drawing.resolvedTextStyle, scale: scale, multiline: note,
                           backgroundColor: note ? edit.drawing.noteTextBackgroundColor : nil,
                           cancel: cancel, save: save)
            .opacity(note ? edit.drawing.style.opacity : 1)
            .frame(width: width, height: height)
            .position(x: frame.minX + insetX + width / 2, y: frame.minY + insetY + height / 2)
    }
}

private struct InlineDrawingInput: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Binding var text: String
    let style: PDFDrawing.Style
    let scale: CGFloat
    let multiline: Bool
    let backgroundColor: NSColor?
    let cancel: () -> Void
    let save: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = multiline
        scroll.autohidesScrollers = true
        let view = InputView(frame: scroll.contentView.bounds)
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isEditable = isEnabled
        view.importsGraphics = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = multiline
        view.delegate = context.coordinator
        view.multiline = multiline
        view.setAccessibilityLabel(multiline ? "Note text. Command Return to finish editing." : "Annotation text")
        view.string = text
        view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        view.onCommand = { [weak coordinator = context.coordinator] cancel in
            guard let coordinator, coordinator.parent.isEnabled else { return }
            if cancel { coordinator.parent.cancel() } else { coordinator.finish(view: coordinator.view) }
        }
        context.coordinator.view = view
        context.coordinator.monitorClicks()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? InputView else { return }
        context.coordinator.parent = self
        view.isEditable = isEnabled
        // AppKit setters for font and paragraph attributes can alter the selected range.
        let ranges = view.selectedRanges
        let affinity = view.selectionAffinity
        defer { view.setSelectedRanges(ranges, affinity: affinity, stillSelecting: false) }
        let font = NSFontManager.shared.convert(style.font, toSize: max(1, style.fontSize * scale))
        if view.font != font { view.font = font }
        if view.alignment != style.alignment.native { view.alignment = style.alignment.native }
        let color = style.strokeColor
        let background = backgroundColor
        if let background {
            view.textStorage?.addAttribute(.backgroundColor, value: background,
                                          range: NSRange(location: 0, length: (view.string as NSString).length))
            view.typingAttributes[.backgroundColor] = background
        } else {
            view.textStorage?.removeAttribute(.backgroundColor,
                                             range: NSRange(location: 0, length: (view.string as NSString).length))
            view.typingAttributes.removeValue(forKey: .backgroundColor)
        }
        if view.textColor != color { view.textColor = color }
        view.insertionPointColor = color.alphaComponent < 0.25 ? .systemOrange : color.withAlphaComponent(1)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: InlineDrawingInput
        weak var view: InputView?
        private var clickMonitor: Any?
        private var isFinishing = false

        init(_ parent: InlineDrawingInput) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard parent.isEnabled, let view else { return }
            parent.text = view.string
        }

        func monitorClicks() {
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, let view, let window = view.window, event.window === window,
                      let content = window.contentView else { return event }
                let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
                let target = content.hitTest(point)
                if let scroll = view.enclosingScrollView,
                   target === scroll || target?.isDescendant(of: scroll) == true { return event }
                var ancestor = target
                while let current = ancestor {
                    if current is PDFDrawingInspectorHostingView { return event }
                    ancestor = current.superview
                }
                DispatchQueue.main.async { [weak self] in self?.finish(view: self?.view) }
                return event
            }
        }

        func stopMonitoring() {
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
            isFinishing = true
        }

        func finish(view: InputView?) {
            guard parent.isEnabled, !isFinishing, let view else { return }
            isFinishing = true
            // A branch warning can keep this editor open after Save returns.
            defer { DispatchQueue.main.async { [weak self] in self?.isFinishing = false } }
            let text = view.string
            if !parent.multiline && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parent.cancel()
            } else {
                parent.save(text)
            }
        }
    }

    final class InputView: NSTextView {
        var onCommand: ((Bool) -> Void)?
        var multiline = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }

        override func keyDown(with event: NSEvent) {
            if !hasMarkedText() {
                if event.keyCode == 53 {
                    onCommand?(true)
                    return
                }
                if (event.keyCode == 36 || event.keyCode == 76),
                   multiline ? event.modifierFlags.contains(.command) : !event.modifierFlags.contains(.shift) {
                    onCommand?(false)
                    return
                }
            }
            super.keyDown(with: event)
        }
    }
}
