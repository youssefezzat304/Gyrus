import AppKit
import SwiftUI

@Observable
final class PDFSplitHandle {
    var ratio: CGFloat = 0.5
    @ObservationIgnored
    weak var view: NSSplitView? {
        didSet {
            NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: view)
            scheduleBalance()
        }
    }
    @ObservationIgnored private var balanceRequested = false
    @ObservationIgnored private var balanceScheduled = false

    func equalizeNextSplit() {
        ratio = 0.5
        restoreSplit()
    }

    func rememberRatio() {
        guard !balanceRequested, let view, view.arrangedSubviews.count == 2 else { return }
        let available = view.bounds.width - view.dividerThickness
        guard available > 0 else { return }
        ratio = min(0.95, max(0.05, view.arrangedSubviews[0].frame.width / available))
    }

    func restoreSplit() {
        balanceRequested = true
        scheduleBalance()
    }

    func scheduleBalance() {
        guard balanceRequested, !balanceScheduled else { return }
        balanceScheduled = true
        // Wait until SwiftUI has inserted the second pane and AppKit has restored its layout.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.balanceScheduled = false
            guard self.balanceRequested, let split = self.view,
                  split.arrangedSubviews.count == 2, split.bounds.width >= 480 else { return }
            split.layoutSubtreeIfNeeded()
            self.balanceRequested = false
            split.setPosition((split.bounds.width - split.dividerThickness) * self.ratio, ofDividerAt: 0)
        }
    }

}

/// A visible, generous drag surface without changing SwiftUI's managed split-view style.
struct PDFSplitDivider: NSViewRepresentable {
    let handle: PDFSplitHandle
    func makeNSView(context: Context) -> Cover { Cover() }
    func updateNSView(_ view: Cover, context: Context) {
        view.grip.handle = handle
        view.updateGrip()
        DispatchQueue.main.async { [weak view] in view?.updateGrip() }
    }

    final class Cover: NSView {
        let grip = Grip()
        var observer: NSObjectProtocol?
        override init(frame: NSRect) {
            super.init(frame: frame)
            addSubview(grip)
            observer = NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification,
                object: nil, queue: .main) { [weak self] _ in self?.updateGrip() }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
        override func layout() { super.layout(); updateGrip() }
        override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); updateGrip() }
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            return grip.frame.contains(local) ? grip : nil
        }
        func updateGrip() {
            grip.handle?.scheduleBalance()
            guard let split = grip.handle?.view, split.arrangedSubviews.count == 2 else { return }
            let middle = convert(NSPoint(x: split.arrangedSubviews[0].frame.maxX + split.dividerThickness / 2,
                                         y: split.bounds.midY), from: split)
            grip.frame = NSRect(x: middle.x - 7, y: 0, width: 14, height: bounds.height)
            grip.needsDisplay = true
        }
    }

    final class Grip: NSView {
        var handle: PDFSplitHandle?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill()
            bounds.fill()
            NSColor.separatorColor.setFill()
            NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
            NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.midX - 2, y: bounds.midY - 24, width: 4, height: 48),
                         xRadius: 2, yRadius: 2).fill()
        }
        override func mouseDown(with event: NSEvent) {
            guard let split = handle?.view, split.arrangedSubviews.count == 2, let window else { return }
            defer { handle?.rememberRatio() }
            let start = event.locationInWindow.x
            let initial = split.arrangedSubviews[0].frame.maxX
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp { break }
                let proposed = initial + next.locationInWindow.x - start
                split.setPosition(min(max(240, proposed), max(240, split.bounds.width - 240)), ofDividerAt: 0)
            }
        }
    }
}
