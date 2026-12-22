import SwiftUI
import PDFKit

@Observable
final class WorkspaceRuntime {
    var pageJump: PDFPageJump?
    var textSelection: PDFSelection?
    var textSelectionMenuAnchor: CGRect?
    var selectionDismissal: UUID?
    var emphasizedComment: CommentMarker?
    var commentCardFrame: CGRect?
    var commentIndex: [CommentMarker] = []
    var comment: PDFComment?
    var commentPosition: CGRect?
    var commentDraft = ""
    @ObservationIgnored var commentAutosave: Task<Void, Never>?
    var drawing = PDFDrawingSession()
    var folderNavigation = FolderNavigation()
    var search = DocumentSearch()
}
