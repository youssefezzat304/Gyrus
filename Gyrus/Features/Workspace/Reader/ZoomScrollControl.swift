import AppKit
import SwiftUI

/// Mouse wheels use discrete ticks; trackpads accumulate pixels into controlled zoom steps.
struct ZoomScrollAccumulator {
    private var remainder: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0

    mutating func steps(delta: CGFloat, precise: Bool, inverted: Bool, timestamp: TimeInterval) -> Int {
        guard delta.isFinite else { return 0 }
        let amount = (inverted ? -delta : delta) / (precise ? 8 : 1)
        if timestamp - lastTimestamp > 0.25 || remainder * amount < 0 { remainder = 0 }
        lastTimestamp = timestamp
        remainder += amount
        let steps = Int(remainder.rounded(.towardZero))
        remainder -= CGFloat(steps)
        return steps
    }

    mutating func reset() { remainder = 0 }
}

struct ZoomScrollControl: NSViewRepresentable {
    @Binding var value: Int
    var range = 50...400
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) {
        view.adjust = { steps in
            value = min(range.upperBound, max(range.lowerBound, value + steps * 5))
        }
    }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.stop() }

    final class Monitor: NSView {
        var adjust: ((Int) -> Void)?
        private var accumulator = ZoomScrollAccumulator()
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === self.window,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                // Consume events here so the PDF underneath never scrolls while adjusting zoom.
                guard event.momentumPhase.isEmpty else { self.accumulator.reset(); return nil }
                if event.phase.contains(.began) { self.accumulator.reset() }
                let steps = self.accumulator.steps(delta: event.scrollingDeltaY,
                    precise: event.hasPreciseScrollingDeltas, inverted: event.isDirectionInvertedFromDevice,
                    timestamp: event.timestamp)
                if steps != 0 { self.adjust?(steps) }
                if event.phase.contains(.ended) || event.phase.contains(.cancelled) { self.accumulator.reset() }
                return nil
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            accumulator.reset()
        }
    }
}
