import SwiftUI

struct MarkdownToolbar: View {
    @Bindable var controller: MarkdownEditorController
    var commands = MarkdownCommand.allCases
    var reference: MarkdownReference?
    private var state: MarkdownSelection { controller.selection }
    private let shortcuts: [MarkdownCommand: String] = [
        .bold: "⌘B", .italic: "⌘I", .strikethrough: "⇧⌘X", .inlineCode: "⌘E", .link: "⌘K",
        .bullets: "⇧⌘8", .numberedList: "⇧⌘7", .quote: "⇧⌘."
    ]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row([[.bold, .italic, .strikethrough], [.bullets, .numberedList, .tasks], [.quote, .inlineCode, .codeBlock], [.link]])
            row([[.bold, .italic, .strikethrough], [.bullets, .numberedList], [.link]])
            row([[.bold, .italic]])
            row([])
        }
        .font(.system(size: 13, weight: .medium))
        .popover(item: $controller.link) { item in
            MarkdownLinkForm(link: item, controller: controller)
        }
    }

    private func row(_ groups: [[MarkdownCommand]]) -> some View {
        let hidden = commands.filter { $0 != .heading && !groups.joined().contains($0) }
        return HStack(spacing: 2) {
            if commands.contains(.heading) { paragraphMenu }
            ForEach(groups.indices, id: \.self) { index in
                let visible = groups[index].filter(commands.contains)
                if !visible.isEmpty {
                    Divider().frame(height: 15).padding(.horizontal, 3)
                    ForEach(visible) { command in
                        let active = state.active.contains(command)
                        let mixed = state.mixed.contains(command)
                        Button { controller.apply(command) } label: {
                            Image(systemName: command.symbol)
                                .foregroundStyle(active ? Color.teal : Color.primary)
                                .frame(width: 28, height: 28)
                                .background(.teal.opacity(active ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 6))
                                .overlay(alignment: .bottom) {
                                    if mixed { Capsule().fill(.teal).frame(width: 10, height: 2) }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(MarkdownButtonStyle())
                        .help(command.title + (shortcuts[command].map { "  " + $0 } ?? ""))
                        .accessibilityLabel(command.title)
                        .accessibilityValue(mixed ? "Mixed" : active ? "On" : "Off")
                    }
                }
            }
            if groups.count >= 4 {
                Menu { insertions } label: { icon("plus") }.help("Insert")
            }
            Menu {
                ForEach(hidden) { command in menuItem(command) }
                if groups.count < 4 { Menu("Insert") { insertions } }
                Divider()
                ForEach(MarkdownMode.allCases, id: \.self) { mode in
                    Button { controller.mode = mode } label: {
                        Label(mode.rawValue, systemImage: controller.mode == mode ? "checkmark" : "text.alignleft")
                    }
                }
            } label: { icon("ellipsis") }
            .help("Formatting and viewing modes")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).frame(width: 28, height: 28).contentShape(Rectangle())
    }

    private func menuItem(_ command: MarkdownCommand) -> some View {
        Button { controller.apply(command) } label: {
            Label(command.title, systemImage: state.mixed.contains(command) ? "minus" :
                    state.active.contains(command) ? "checkmark" : command.symbol)
        }
    }

    private var paragraphMenu: some View {
        Menu {
            ForEach(0...6, id: \.self) { level in
                Button { controller.heading(level) } label: {
                    Label((level == 0 ? "Text" : "Heading \(level)") + "     ⌥⌘\(level)",
                          systemImage: state.heading == level ? "checkmark" : "textformat")
                }
            }
            Divider()
            menuItem(.quote)
            menuItem(.codeBlock)
        } label: {
            HStack(spacing: 3) {
                Text(state.heading < 0 ? "—" : state.heading == 0 ? "Text" : "H\(state.heading)")
                Image(systemName: "chevron.down").font(.caption2)
            }.frame(width: 46, height: 28)
        }.help("Paragraph style")
    }

    @ViewBuilder private var insertions: some View {
        Button("Table") { controller.insert("| Column 1 | Column 2 |\n| --- | --- |\n| A | B |") }
        Button("Horizontal Divider") { controller.insert("---") }
        menuItem(.codeBlock)
        Button("Math Equation") { controller.insert("$$\nx = y\n$$") }
        menuItem(.tasks)
        Button("Image") { controller.insert("![Description](https://)", block: false) }
        if let reference {
            Button(reference.title) { controller.insert(reference.source, block: false) }
        }
    }
}

private struct MarkdownButtonStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(configuration.isPressed ? 0.16 : hovered ? 0.09 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .onHover { hovered = $0 }
    }
}

private struct MarkdownLinkForm: View {
    @State var link: MarkdownLink
    let controller: MarkdownEditorController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(link.existing ? "Edit Link" : "Insert Link").font(.headline)
            TextField("Text", text: $link.label)
            TextField("URL", text: $link.address)
            HStack {
                if link.existing {
                    Button("Remove") { finish(link.label) }
                }
                Spacer()
                Button("Cancel") { controller.link = nil }.keyboardShortcut(.cancelAction)
                Button(link.existing ? "Apply" : "Insert") {
                    finish("[\(link.label)](\(link.address))")
                }
                .keyboardShortcut(.defaultAction)
                .disabled(link.label.isEmpty || MarkdownLink.webURL(link.address) == nil)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(14).frame(width: 300)
    }

    private func finish(_ value: String) {
        controller.link = nil
        controller.replace(link.range, with: value)
    }
}
