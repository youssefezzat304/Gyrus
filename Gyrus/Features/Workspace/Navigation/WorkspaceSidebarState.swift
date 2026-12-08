import SwiftUI

/// Panel visibility and placement belong to the workspace; panel contents belong to each PDF.
@Observable
final class WorkspaceSidebarState {
    var layout: ReaderSidebarLayout
    var showsSearch: Bool

    init(layout: ReaderSidebarLayout = ReaderSidebarLayout(), showsSearch: Bool = false) {
        self.layout = layout
        self.showsSearch = showsSearch
    }
}
