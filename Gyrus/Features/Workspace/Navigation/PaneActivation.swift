import AppKit
import SwiftUI

struct PaneActivation: NSViewRepresentable {
    let overlayRegions: WorkspaceOverlayRegions
    let activate: () -> Void
    var splitViewFound: (NSSplitView) -> Void = { _ in }
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.overlayRegions = overlayRegions; view.activate = activate; view.splitViewFound = splitViewFound }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.stop() }
    final class Monitor: NSView {
        var overlayRegions: WorkspaceOverlayRegions?
        var activate: (() -> Void)?
        var splitViewFound: ((NSSplitView) -> Void)?
        var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            stop()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                var ancestor = self?.superview
                while let view = ancestor {
                    if let split = view as? NSSplitView {
                        self?.splitViewFound?(split)
                        break
                    }
                    ancestor = view.superview
                }
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .scrollWheel, .magnify]) { [weak self] event in
                if let self, event.window === self.window, self.overlayRegions?.contains(windowPoint: event.locationInWindow, window: event.window) != true, self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { self.activate?() }
                return event
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
