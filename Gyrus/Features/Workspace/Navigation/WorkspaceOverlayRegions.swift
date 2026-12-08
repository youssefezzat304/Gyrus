import AppKit
import SwiftUI

final class WorkspaceOverlayRegions {
    private let panels = NSHashTable<OverlayRegionAnchor.Anchor>.weakObjects()
    private let pdfs = NSHashTable<NSView>.weakObjects()
    weak var workspace: NSView?

    func register(_ view: OverlayRegionAnchor.Anchor) { panels.add(view) }
    func registerPDF(_ view: NSView) { pdfs.add(view) }

    func contains(windowPoint: CGPoint, window: NSWindow?) -> Bool {
        panels.allObjects.contains { view in
            guard view.window != nil, view.window === window else { return false }
            return NSBezierPath(roundedRect: view.bounds, xRadius: view.radius, yRadius: view.radius)
                .contains(view.convert(windowPoint, from: nil))
        }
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
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.radius = radius
        if workspace { regions.workspace = view } else { regions.register(view) }
    }
    final class Anchor: NSView {
        var radius: CGFloat = 16
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
