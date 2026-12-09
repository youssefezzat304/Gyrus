import SwiftUI
import UniformTypeIdentifiers

/// Installed on the canvas below floating controls, so native sidebar clicks remain unaffected.
struct DocumentFileDrop: ViewModifier {
    let open: (URL) -> Void

    func body(content: Content) -> some View {
        content.onDrop(of: [.fileURL], isTargeted: nil) { providers in
            let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
            guard !files.isEmpty else { return false }
            for provider in files {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, ImageDocumentIO.supports(url) else { return }
                    Task { @MainActor in open(url) }
                }
            }
            return true
        }
    }
}
