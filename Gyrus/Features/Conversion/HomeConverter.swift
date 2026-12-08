import SwiftUI
import UniformTypeIdentifiers

struct HomeConverter: View {
    @Environment(\.colorScheme) private var scheme
    private var colors: WorkspaceColors { WorkspaceColors(dark: scheme == .dark) }
    @State private var source: ConversionFormat = .docx
    @State private var destination: ConversionFormat = .pdf
    @State private var input: URL?
    @State private var output: ConvertedFile?
    @State private var selectingInput = false
    @State private var savingOutput = false
    @State private var conversionError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Convert Files", systemImage: "arrow.left.arrow.right")
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: 16) {
                formatPicker("From", selection: $source, formats: ConversionFormat.inputs)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                formatPicker("To", selection: $destination, formats: source.outputs)
                WorkspaceDivider(vertical: true).frame(height: 24)

                Button {
                    selectingInput = true
                } label: {
                    Text(input?.lastPathComponent ?? "Select File…")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 105, maxWidth: 170)
                }
                .buttonStyle(WorkspaceActionButtonStyle())
                .accessibilityLabel("Select File")
                .accessibilityValue(input?.lastPathComponent ?? "")
                .help(input?.lastPathComponent ?? "Select a file to convert")

                Button("Convert", action: convert)
                    .buttonStyle(WorkspaceActionButtonStyle(role: .primary))
                    .disabled(input == nil)
            }
            .font(.system(size: 13))
        }
        .padding(16)
        .onChange(of: source) { _, selected in
            input = nil
            if !selected.outputs.contains(destination), let first = selected.outputs.first {
                destination = first
            }
        }
        .fileImporter(isPresented: $selectingInput, allowedContentTypes: [source.contentType]) { result in
            switch result {
            case .success(let url): input = url
            case .failure(let error): conversionError = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $savingOutput, document: output, contentTypes: [destination.contentType],
                      defaultFilename: input?.deletingPathExtension().lastPathComponent, onCompletion: { result in
            if case .failure(let error) = result { conversionError = error.localizedDescription }
            output = nil
        }, onCancellation: { output = nil })
        .alert("Conversion Failed", isPresented: Binding(
            get: { conversionError != nil },
            set: { if !$0 { conversionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(conversionError ?? "")
        }
    }

    private func formatPicker(_ title: String, selection: Binding<ConversionFormat>,
                              formats: [ConversionFormat]) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Menu {
                Picker(title, selection: selection) {
                    ForEach(formats, id: \.self) { format in
                        Text(format.rawValue).tag(format)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack {
                    Text(selection.wrappedValue.rawValue)
                    Spacer(minLength: 10)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .frame(height: 32)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 120, height: 32)
            .background { WorkspaceSurface(kind: .field, radius: 8) }
            .foregroundStyle(colors.text)
            .tint(colors.text)
            .accessibilityLabel(title)
            .accessibilityValue(selection.wrappedValue.rawValue)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func convert() {
        guard let input else { return }
        do {
            output = try ConvertedFile(data: DocumentConversion.convert(input, from: source, to: destination))
            savingOutput = true
        } catch {
            conversionError = error.localizedDescription
        }
    }
}

private struct ConvertedFile: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf, .plainText, .tiff]
    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

#if DEBUG
extension HomeConverter {
    static func fixture(source: ConversionFormat, input: URL?) -> Self {
        var view = Self()
        view._source = State(initialValue: source)
        view._destination = State(initialValue: source.outputs.first ?? .pdf)
        view._input = State(initialValue: input)
        return view
    }
}
#endif
