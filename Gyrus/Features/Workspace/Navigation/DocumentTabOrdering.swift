import Foundation
import CoreGraphics

struct DocumentTabSlide {
    let id: UUID
    let origin: CGFloat
    let width: CGFloat
    var translation: CGFloat = 0

    func center(in frames: [UUID: CGRect]) -> CGFloat {
        let lower = frames.values.map(\.minX).min() ?? origin
        let upper = max(lower, (frames.values.map(\.maxX).max() ?? origin + width) - width)
        return min(upper, max(lower, origin + translation)) + width / 2
    }

    func offset(in frames: [UUID: CGRect]) -> CGFloat {
        center(in: frames) - width / 2 - (frames[id]?.minX ?? origin)
    }
}

enum DocumentTabOrdering {
    /// Cross a neighbor's midpoint to make room, using layout frames before the held-tab offset.
    static func destination(_ ids: [UUID], frames: [UUID: CGRect], moving id: UUID,
                            center: CGFloat) -> (id: UUID, after: Bool)? {
        guard let index = ids.firstIndex(of: id), let frame = frames[id] else { return nil }
        if center > frame.midX {
            if let target = ids.dropFirst(index + 1).last(where: { center > (frames[$0]?.midX ?? .infinity) }) {
                return (target, true)
            }
        } else if let target = ids.prefix(index).first(where: { center < (frames[$0]?.midX ?? -.infinity) }) {
            return (target, false)
        }
        return nil
    }

    static func reordered<T: Identifiable>(_ items: [T], moving id: T.ID, relativeTo target: T.ID, after: Bool) -> [T] {
        guard id != target, let source = items.firstIndex(where: { $0.id == id }),
              items.contains(where: { $0.id == target }) else { return items }
        var result = items
        let item = result.remove(at: source)
        let destination = result.firstIndex(where: { $0.id == target })!
        result.insert(item, at: destination + (after ? 1 : 0))
        return result
    }
}
