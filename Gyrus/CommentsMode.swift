import AppKit
import PDFKit
import SwiftUI

struct CommentMarker: Identifiable, Equatable {
    let id: String
    let number: Int
    let pageNumber: Int
    let page: PDFPage
    let annotation: PDFAnnotation
    let bounds: CGRect
    let textBounds: [CGRect]
    let text: String
    var y: CGFloat = 0

    static func index(_ document: PDFDocument) -> [Self] {
        var numbers: [String: Int] = [:]
        return (0..<document.pageCount).flatMap { pageIndex -> [Self] in
            guard let page = document.page(at: pageIndex) else { return [] }
            return page.annotations.enumerated().compactMap { index, annotation in
                let legacy = annotation.type == "Text"
                guard let text = PDFMarkup.commentText(in: annotation) ?? (legacy ? annotation.contents : nil),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let id = "\(pageIndex):\(index)"
                let name = annotation.value(forAnnotationKey: .name) as? String
                let group = name.flatMap { $0.hasPrefix("gyrus-comment/") ? $0 : nil } ?? id
                let number = numbers[group] ?? numbers.count + 1
                numbers[group] = number
                let regions = legacy ? [annotation.bounds] : PDFMarkup.quadRegions(of: annotation)
                let bounds = regions.reduce(CGRect.null) { $0.union($1) }
                guard !bounds.isEmpty else { return nil }
                return Self(id: id, number: number, pageNumber: pageIndex + 1, page: page, annotation: annotation, bounds: bounds, textBounds: regions, text: text)
            }
        }
    }

    var label: String { "Comment \(number) on page \(pageNumber)" }
    var excerpt: String { String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60)) }
}

enum CommentControlFocus: Hashable {
    case rail, marker(String)
}

struct CommentGutter: View {
    static let width: CGFloat = 34
    let markers: [CommentMarker]
    let open: (CommentMarker) -> Void
    @FocusState.Binding var focus: CommentControlFocus?

    var body: some View {
        GeometryReader { geometry in
            ForEach(Array(Self.clusters(markers, height: geometry.size.height).enumerated()), id: \.offset) { _, group in
                if let first = group.first {
                    Group {
                        if group.count == 1 {
                            Button { open(first) } label: { badge("\(first.number)") }
                                .buttonStyle(.plain)
                                .accessibilityLabel(first.label)
                                .help(first.label)
                        } else {
                            Menu {
                                ForEach(group) { marker in
                                    Button("\(marker.label) · \(marker.excerpt)") { open(marker) }
                                }
                            } label: {
                                badge("\(group.count)⋯")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .accessibilityLabel("\(group.count) nearby comments")
                        }
                    }
                    .focused($focus, equals: .marker(first.id))
                    .position(x: Self.width / 2, y: min(max(first.y, 13), max(13, geometry.size.height - 13)))
                }
            }
        }
        .frame(width: Self.width)
    }

    private func badge(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .frame(width: 30, height: 24)
            .background(Color.accentColor.opacity(0.22),
                        in: UnevenRoundedRectangle(bottomTrailingRadius: 8, topTrailingRadius: 8))
            .contentShape(Rectangle())
    }

    static func clusters(_ markers: [CommentMarker], height: CGFloat) -> [[CommentMarker]] {
        var groups: [[CommentMarker]] = []
        var previousY = -CGFloat.infinity
        for marker in markers.sorted(by: { $0.y == $1.y ? $0.number < $1.number : $0.y < $1.y }) {
            let y = min(max(marker.y, 13), max(13, height - 13))
            if y - previousY < 26, !groups.isEmpty {
                groups[groups.count - 1].append(marker)
            } else {
                groups.append([marker])
            }
            previousY = y
        }
        return groups
    }
}

struct CommentActivityMonitor: NSViewRepresentable {
    let activity: () -> Void

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.activity = activity }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.stop() }

    final class Monitor: NSView {
        var activity: (() -> Void)?
        private var token: Any?
        private weak var trackedWindow: NSWindow?
        private var acceptedMouseMoves = false

        override func viewWillMove(toWindow window: NSWindow?) {
            stop()
            super.viewWillMove(toWindow: window)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            trackedWindow = window
            acceptedMouseMoves = window.acceptsMouseMovedEvents
            window.acceptsMouseMovedEvents = true
            let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown,
                                                 .leftMouseDragged, .rightMouseDragged, .scrollWheel,
                                                 .keyDown, .magnify, .swipe]
            token = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                if let self, event.window === self.trackedWindow { self.activity?() }
                return event
            }
        }

        func stop() {
            if let token { NSEvent.removeMonitor(token) }
            token = nil
            trackedWindow?.acceptsMouseMovedEvents = acceptedMouseMoves
            trackedWindow = nil
        }
    }
}
