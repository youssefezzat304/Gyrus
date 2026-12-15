import AppKit
import SwiftUI

final class WorkspaceOverlayRegions {
    private let panels = NSHashTable<OverlayRegionAnchor.Anchor>.weakObjects()
    private let pdfs = NSHashTable<NSView>.weakObjects()
    weak var workspace: NSView?
    weak var textSelectionMenu: OverlayRegionAnchor.Anchor?

    func register(_ view: OverlayRegionAnchor.Anchor) { panels.add(view) }
    func registerPDF(_ view: NSView) { pdfs.add(view) }

    func contains(windowPoint: CGPoint, window: NSWindow?) -> Bool {
        panels.allObjects.contains { $0.contains(windowPoint: windowPoint, in: window) }
    }

    func acceptsDrop(at point: CGPoint) -> Bool {
        guard let workspace, let window = workspace.window else { return false }
        let windowPoint = workspace.convert(point, to: nil)
        guard !contains(windowPoint: windowPoint, window: window) else { return false }
        return pdfs.allObjects.contains { $0.window === window && $0.bounds.contains($0.convert(windowPoint, from: nil)) }
    }
}

struct OverlayRegionAnchor: NSViewRepresentable {
    let regions: WorkspaceOverlayRegions
    var workspace = false
    var radius: CGFloat = 16
    var textSelectionMenu = false
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.radius = radius
        if workspace {
            regions.workspace = view
        } else {
            regions.register(view)
            if textSelectionMenu { regions.textSelectionMenu = view }
        }
    }
    final class Anchor: NSView {
        var radius: CGFloat = 16
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func contains(windowPoint: CGPoint, in window: NSWindow?) -> Bool {
            guard self.window != nil, self.window === window else { return false }
            return NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
                .contains(convert(windowPoint, from: nil))
        }
    }
}
