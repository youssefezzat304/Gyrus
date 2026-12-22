import SwiftUI

struct MarkdownToolbar: View {
    let controller: MarkdownEditorController
    var commands = MarkdownCommand.allCases

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 1) {
                ForEach(commands) { command in
                    Button { controller.apply(command) } label: {
                        Image(systemName: command.symbol)
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(FloatingIconButtonStyle())
                    .help(command.title)
                    .accessibilityLabel(command.title)
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            Menu {
                ForEach(commands) { command in
                    Button { controller.apply(command) } label: {
                        Label(command.title, systemImage: command.symbol)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Markdown formatting")
            .accessibilityLabel("Markdown formatting")
        }
    }
}
