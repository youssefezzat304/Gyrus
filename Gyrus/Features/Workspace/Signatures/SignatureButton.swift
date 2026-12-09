import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SignatureButton: View {
    let canAnnotate: Bool
    let place: (Data) -> Void
    @State private var library = SignatureLibrary.shared
    @State private var showsLibrary = false
    @State private var showsCreator = false

    var body: some View {
        ReaderButton("Signature", symbol: "signature", isSelected: showsLibrary) { showsLibrary.toggle() }
            .disabled(!canAnnotate)
            .help(canAnnotate ? "Signatures" : "This document does not allow annotations")
            .popover(isPresented: $showsLibrary, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Signatures").font(.headline)
                    if library.signatures.isEmpty {
                        Text("Create a signature to place on your documents.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(spacing: 8) {
                                ForEach(library.signatures) { signature in
                                    HStack {
                                        Button {
                                            showsLibrary = false
                                            place(signature.png)
                                        } label: {
                                            if let image = NSImage(data: signature.png) {
                                                Image(nsImage: image).resizable().scaledToFit()
                                                    .frame(width: 210, height: 58).padding(6)
                                                    .background(.white, in: RoundedRectangle(cornerRadius: 6))
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Place signature from \(signature.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                        ReaderButton("Delete Signature", symbol: "trash") { library.remove(signature.id) }
                                    }
                                }
                            }
                        }.frame(maxHeight: 260)
                    }
                    if let error = library.error { Text(error).font(.caption).foregroundStyle(.red) }
                    Divider()
                    Button("Create Signature…", systemImage: "plus") {
                        showsLibrary = false
                        showsCreator = true
                    }.buttonStyle(WorkspaceActionButtonStyle(role: .primary))
                }.padding(16).frame(width: 290).modifier(WorkspaceScope(enabled: true))
            }
            .sheet(isPresented: $showsCreator) { SignatureCreator(library: library) }
    }
}

private struct SignatureCreator: View {
    enum Method: String, CaseIterable { case trackpad = "Trackpad", image = "Image", keyboard = "Keyboard" }
    let library: SignatureLibrary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var method = Method.trackpad
    @State private var strokes: [[CGPoint]] = []
    @State private var imported: Data?
    @State private var removal = 0.8
    @State private var text = ""
    @State private var fontName = "SnellRoundhand"
    @State private var error: String?
    private let size = CGSize(width: 640, height: 300)

    private var signature: Data? {
        switch method {
        case .image:
            guard let imported, let image = NSBitmapImageRep(data: imported)?.cgImage else { return nil }
            return SignatureRaster.normalized(image, removal: removal)
        case .keyboard:
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return SignatureRaster.render(size: size) { context in
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                defer { NSGraphicsContext.restoreGraphicsState() }
                let font = NSFont(name: fontName, size: 64) ?? NSFont.systemFont(ofSize: 64)
                let value = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
                let scale = min(1, 600 / max(1, value.size().width))
                context.translateBy(x: 20, y: 110)
                context.scaleBy(x: scale, y: scale)
                value.draw(at: .zero)
            }
        case .trackpad:
            guard strokes.contains(where: { $0.count > 1 }) else { return nil }
            return SignatureRaster.render(size: size) { context in
                context.setStrokeColor(NSColor.black.cgColor)
                context.setLineWidth(2.5); context.setLineCap(.round); context.setLineJoin(.round)
                for stroke in strokes where stroke.count > 1 {
                    context.beginPath(); context.move(to: stroke[0])
                    for point in stroke.dropFirst() { context.addLine(to: point) }
                    context.strokePath()
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Create Signature").font(.title2.weight(.semibold))
            methodSelector
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.white)
                if method == .trackpad {
                    SignatureCapture(strokes: $strokes).frame(width: size.width, height: size.height)
                        .accessibilityLabel("Draw your signature")
                } else if let signature, let image = NSImage(data: signature) {
                    Image(nsImage: image).resizable().scaledToFit().padding(24)
                } else {
                    Text(method == .image ? "Choose an image of your signature" : "Type your name below")
                        .foregroundStyle(Color.gray)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.gray.opacity(0.3)) }
            Group {
                if method == .trackpad {
                    Text("Draw with your mouse, or move one finger on the trackpad. Lift your finger to start a new stroke.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if method == .keyboard {
                    HStack {
                        TextField("Your signature", text: $text).textFieldStyle(.roundedBorder).onSubmit(save)
                        Picker("Font", selection: $fontName) {
                            Text("Script").tag("SnellRoundhand")
                            Text("Handwriting").tag("Noteworthy-Light")
                            Text("System").tag("Helvetica")
                        }.frame(width: 200)
                    }
                } else {
                    HStack {
                        Button("Add File…", action: chooseImage)
                            .buttonStyle(WorkspaceActionButtonStyle(role: .primary))
                        Text("Remove background").font(.callout)
                        Slider(value: $removal, in: 0...1).frame(width: 150)
                            .accessibilityLabel("Remove white background")
                    }
                }
            }
            .frame(width: size.width, height: 44, alignment: .leading)
            if let error = error ?? library.error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Button {
                    switch method {
                    case .trackpad: strokes = []
                    case .image: imported = nil
                    case .keyboard: text = ""
                    }
                    error = nil
                } label: {
                    Text("Clear").foregroundStyle(.black)
                }
                .buttonStyle(WorkspaceActionButtonStyle(role: .primary,
                                                       backgroundColor: Color(red: 0.90, green: 0.43, blue: 0.43)))
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(WorkspaceActionButtonStyle(role: .primary))
                    .keyboardShortcut(.cancelAction)
                Button("Done", action: save).keyboardShortcut(.defaultAction)
                    .buttonStyle(WorkspaceActionButtonStyle(role: .primary))
                    .disabled(signature == nil)
            }
        }.padding(24).modifier(WorkspaceScope(enabled: true))
    }

    private var methodSelector: some View {
        let colors = WorkspaceColors(dark: colorScheme == .dark)
        return HStack(spacing: 0) {
            ForEach(Method.allCases, id: \.self) { item in
                Button { method = item } label: {
                    Text(item.rawValue)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(method == item ? colors.text : colors.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background {
                            if method == item {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(colors.raised)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 7).strokeBorder(colors.edge, lineWidth: 1)
                                    }
                                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 2, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(method == item ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(width: 360)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(colors.field)
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(colors.edge, lineWidth: 1) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Signature creation method")
    }

    private func save() {
        guard let signature else { return }
        if library.add(signature) { dismiss() }
    }
    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ImageDocumentIO.imageTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { imported = try SignatureRaster.imported(url, removal: 0); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct SignatureCapture: NSViewRepresentable {
    @Binding var strokes: [[CGPoint]]
    func makeNSView(context: Context) -> CaptureView { CaptureView() }
    func updateNSView(_ view: CaptureView, context: Context) {
        view.strokes = strokes
        view.change = { strokes = $0 }
        view.needsDisplay = true
    }
    final class CaptureView: NSView {
        var strokes: [[CGPoint]] = []
        var change: (([[CGPoint]]) -> Void)?
        override init(frame: NSRect) {
            super.init(frame: frame)
            allowedTouchTypes = [.indirect]
            wantsRestingTouches = false
        }
        required init?(coder: NSCoder) { nil }
        override var acceptsFirstResponder: Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            strokes.append([convert(event.locationInWindow, from: nil)]); publish()
        }
        override func mouseDragged(with event: NSEvent) {
            append(convert(event.locationInWindow, from: nil))
        }
        override func touchesBegan(with event: NSEvent) {
            guard event.touches(matching: .touching, in: self).count == 1,
                  let touch = event.touches(matching: .began, in: self).first else { return }
            strokes.append([point(touch)]); publish()
        }
        override func touchesMoved(with event: NSEvent) {
            guard event.touches(matching: .touching, in: self).count == 1,
                  let touch = event.touches(matching: .moved, in: self).first else { return }
            append(point(touch))
        }
        private func point(_ touch: NSTouch) -> CGPoint {
            CGPoint(x: touch.normalizedPosition.x * bounds.width, y: touch.normalizedPosition.y * bounds.height)
        }
        private func append(_ point: CGPoint) {
            guard !strokes.isEmpty else { return }
            strokes[strokes.count - 1].append(CGPoint(x: min(bounds.width, max(0, point.x)), y: min(bounds.height, max(0, point.y))))
            publish()
        }
        private func publish() { change?(strokes); needsDisplay = true }
        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(2.5); context.setLineCap(.round); context.setLineJoin(.round)
            for stroke in strokes where stroke.count > 1 {
                context.beginPath(); context.move(to: stroke[0])
                for point in stroke.dropFirst() { context.addLine(to: point) }
                context.strokePath()
            }
        }
    }
}
