import AppKit
import SwiftUI

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}
var wheel = ZoomScrollAccumulator()
check(wheel.steps(delta: 1, precise: false, inverted: false, timestamp: 1) == 1, "Wheel up")
check(wheel.steps(delta: -1, precise: false, inverted: false, timestamp: 1.1) == -1, "Wheel down")
check(wheel.steps(delta: -1, precise: false, inverted: true, timestamp: 1.2) == 1, "Natural scrolling direction")
var trackpad = ZoomScrollAccumulator()
for tick in 0..<7 {
    check(trackpad.steps(delta: 1, precise: true, inverted: false, timestamp: 2 + Double(tick) * 0.01) == 0, "Accumulate small trackpad deltas")
}
check(trackpad.steps(delta: 1, precise: true, inverted: false, timestamp: 2.08) == 1, "Accumulated trackpad step")
_ = trackpad.steps(delta: 4, precise: true, inverted: false, timestamp: 2.09)
check(trackpad.steps(delta: -8, precise: true, inverted: false, timestamp: 2.1) == -1, "Direction reversal clears previous remainder")
_ = trackpad.steps(delta: 4, precise: true, inverted: false, timestamp: 3)
check(trackpad.steps(delta: 4, precise: true, inverted: false, timestamp: 4) == 0, "Separate gestures do not accumulate")
trackpad.reset()
check(trackpad.steps(delta: 4, precise: true, inverted: false, timestamp: 4.1) == 0, "Reset clears pending movement")

let app = NSApplication.shared
var zoom = 125
let host = NSHostingView(rootView: ZoomScrollControl(value: Binding(get: { zoom }, set: { zoom = $0 })).frame(width: 80, height: 30))
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
window.contentView = host
window.makeKeyAndOrderFront(nil)
host.layoutSubtreeIfNeeded()
RunLoop.current.run(until: Date().addingTimeInterval(0.1))
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
let monitor = descendants(host).compactMap { $0 as? ZoomScrollControl.Monitor }.first!
monitor.adjust?(1)
check(zoom == 130, "Scroll updates the bound zoom percentage")
monitor.adjust?(-1)
check(zoom == 125, "Reverse scroll updates the bound zoom percentage")
monitor.adjust?(100)
check(zoom == 400, "Upper zoom limit")
monitor.adjust?(-100)
check(zoom == 50, "Lower zoom limit")
window.orderOut(nil)
print("PASS: wheel direction, natural scrolling, trackpad accumulation/reset/reversal, zoom binding, and 50–400% limits")
