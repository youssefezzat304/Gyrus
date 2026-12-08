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

    static func connected<T: Identifiable>(_ items: [T], group: [T.ID]) -> [T] {
        guard group.count == 2, Set(group).count == 2, let first = items.firstIndex(where: { group.contains($0.id) }) else { return items }
        // The group order is the screen order: left pane first, right pane second.
        let members = group.compactMap { id in items.first { $0.id == id } }
        guard members.count == 2 else { return items }
        var result = items.filter { !group.contains($0.id) }
        result.insert(contentsOf: members, at: first)
        return result
    }

    static func units<ID: Hashable>(_ ids: [ID], group: [ID]) -> [[ID]] {
        var result: [[ID]] = []
        for id in ids {
            if group.contains(id) {
                if !result.contains(where: { $0.contains(id) }) { result.append(group.filter { ids.contains($0) }) }
            } else { result.append([id]) }
        }
        return result
    }

    static func reordered<T: Identifiable>(_ items: [T], moving id: T.ID, relativeTo target: T.ID,
                                           after: Bool, group: [T.ID] = []) -> [T] {
        let items = connected(items, group: group)
        let moving = group.contains(id) ? group : [id]
        guard !moving.contains(target), items.contains(where: { $0.id == id }),
              items.contains(where: { $0.id == target }) else { return items }
        let moved = items.filter { moving.contains($0.id) }
        var result = items.filter { !moving.contains($0.id) }
        let targets = group.contains(target) ? group : [target]
        let indices = result.indices.filter { targets.contains(result[$0].id) }
        guard let destination = after ? indices.last : indices.first else { return items }
        result.insert(contentsOf: moved, at: destination + (after ? 1 : 0))
        return result
    }
}
