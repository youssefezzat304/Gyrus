import SwiftUI
import UniformTypeIdentifiers

enum MarkdownInsertion: String, Identifiable {
    case table = "Table", image = "Image", math = "Math Equation", code = "Code Block", page = "Page Reference"
    var id: Self { self }
}

struct MarkdownInsertionForm: View {
    let kind: MarkdownInsertion
    let controller: MarkdownEditorController
    let reference: MarkdownReference?
    @State private var columns = 3
    @State private var rows = 2
    @State private var value = ""
    @State private var description = ""
    @State private var page = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(kind.rawValue).font(.headline)
            switch kind {
            case .table:
                Stepper("Columns: \(columns)", value: $columns, in: 1...20)
                Stepper("Body rows: \(rows)", value: $rows, in: 1...100)
            case .image:
                TextField("Alternative text", text: $description)
                TextField("Image URL", text: $value)
                Button("Choose Image…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.image]
                    if panel.runModal() == .OK, let url = panel.url {
                        value = url.absoluteString
                        if description.isEmpty { description = url.deletingPathExtension().lastPathComponent }
                    }
                }
                Text("Local files are linked by path.").font(.caption).foregroundStyle(.secondary)
            case .math:
                TextEditor(text: $value).font(.body.monospaced()).frame(height: 90)
            case .code:
                Picker("Language", selection: $value) {
                    Text("Plain text").tag("")
                    ForEach(["swift","python","javascript","typescript","java","cpp","c","css","html","json","bash","sql","rust"], id: \.self) {
                        Text($0).tag($0)
                    }
                }
            case .page:
                if let reference {
                    HStack {
                        TextField("Page", value: $page, format: .number.grouping(.never))
                        Stepper("of \(reference.count)", value: $page, in: 1...reference.count)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { controller.insertion = nil }.keyboardShortcut(.cancelAction)
                Button("Insert", action: insert).disabled(!valid).keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(14).frame(width: 290)
        .onAppear {
            if let reference { page = reference.current }
            if kind == .math, let view = controller.textView {
                value = (view.string as NSString).substring(with: view.selectedRange())
            }
        }
    }

    private var valid: Bool {
        switch kind {
        case .page: return page > 0 && page <= (reference?.count ?? 0)
        case .math: return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .image:
            guard let url = URL(string: value) else { return false }
            return url.isFileURL || (["https","http"].contains(url.scheme) && url.host != nil)
        default: return true
        }
    }

    private func insert() {
        controller.insertion = nil
        switch kind {
        case .table:
            let header = (1...columns).map { " Column \($0) |" }.joined()
            let divider = String(repeating: " --- |", count: columns)
            let row = "\n|" + String(repeating: "   |", count: columns)
            controller.insert("|" + header + "\n|" + divider + String(repeating: row, count: rows))
        case .image:
            guard let url = URL(string: value) else { return }
            let label = description.replacingOccurrences(of: "]", with: "\\]")
            controller.insert("![\(label)](<\(url.absoluteString)>)", block: false)
        case .math: controller.insert("$$\n\(value)\n$$")
        case .code: controller.insertCode(language: value)
        case .page:
            if let reference { controller.insert(reference.source(page), block: false) }
        }
    }
}
