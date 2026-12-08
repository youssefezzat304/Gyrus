import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let gyrusDocumentTab = UTType(exportedAs: "com.gyrus.document-tab")
}

struct DocumentTabDrag: Codable, Transferable {
    let id: UUID
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .gyrusDocumentTab)
    }
}

enum DocumentTabOrdering {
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
