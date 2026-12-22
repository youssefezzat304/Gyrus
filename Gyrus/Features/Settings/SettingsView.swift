import SwiftUI

enum AppAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum SettingsKey {
    static let restoreTabs = "restoreOpenTabsOnLaunch"
    static let previewFiles = "previewFilesOnSingleClick"
    static let defaultZoom = "defaultPDFZoom"
    static let continuousScrolling = "defaultPDFContinuousScrolling"
    static let sideBySide = "defaultPDFSideBySide"
    static let autoRefreshPDFs = "autoRefreshPDFs"
    static let commentBubbles = "showPDFCommentBubbles"
    static let textSelectionMenu = "showPDFTextSelectionMenu"
    static let textSelectionToolbar = "showPDFTextSelectionToolbar"
}

struct SettingsView: View {
    private enum Section: String, CaseIterable {
        case general = "General"
        case appearance = "Appearance"
        case reading = "Reading"
        case shortcuts = "Keyboard Shortcuts"
        case ai = "AI"

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "circle.lefthalf.filled"
            case .reading: "book"
            case .shortcuts: "keyboard"
            case .ai: "bubble.left"
            }
        }
    }

    @Environment(\.colorScheme) private var scheme
    @State private var section = Section.general
    @State private var shortcutQuery = ""
    @FocusState private var focusedSection: Section?
    @FocusState private var shortcutSearchFocused: Bool
    @AppStorage(SettingsKey.restoreTabs) private var restoreTabs = true
    @AppStorage(SettingsKey.previewFiles) private var previewFiles = true
    @AppStorage("appAppearance") private var appearance: AppAppearance = .system
    @AppStorage(SettingsKey.defaultZoom) private var defaultZoom = 100
    @AppStorage(SettingsKey.continuousScrolling) private var continuousScrolling = true
    @AppStorage(SettingsKey.sideBySide) private var sideBySide = false
    @AppStorage(SettingsKey.autoRefreshPDFs) private var autoRefreshPDFs = true
    @AppStorage(SettingsKey.commentBubbles) private var showsCommentBubbles = true
    @AppStorage(SettingsKey.textSelectionMenu) private var showsTextSelectionMenu = true
    @AppStorage(SettingsKey.textSelectionToolbar) private var showsTextSelectionToolbar = true

    private var colors: WorkspaceColors { WorkspaceColors(dark: scheme == .dark) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Section.allCases, id: \.self) { item in
                    Button { section = item } label: {
                        Label(item.rawValue, systemImage: item.symbol)
                            .labelStyle(.titleAndIcon)
                            .lineLimit(1)
                            .font(.system(size: 13, weight: section == item ? .medium : .regular))
                            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                            .padding(.horizontal, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(WorkspaceRailSelection(selected: section == item))
                    .focused($focusedSection, equals: item)
                    .modifier(WorkspaceFocus(focused: focusedSection == item))
                    .accessibilityAddTraits(section == item ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(width: 216)
            .background(colors.rail)

            WorkspaceDivider(vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(section.rawValue)
                        .font(.system(size: 20, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    controls
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .id(section)
            .modifier(WorkspacePanel())
        }
        .font(.system(size: 13))
        .frame(width: 720, height: 440)
        .modifier(WorkspaceScope(enabled: true))
    }

    @ViewBuilder
    private var controls: some View {
        switch section {
        case .general:
            VStack(alignment: .leading, spacing: 14) {
                toggle("Restore open tabs on launch", isOn: $restoreTabs)
                WorkspaceDivider()
                toggle("Open files in preview on single click", isOn: $previewFiles)
            }
            .toggleStyle(.switch)
        case .appearance:
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearance.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
        case .reading:
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("These defaults apply to PDFs without saved reading settings.")
                        .foregroundStyle(colors.secondary)
                    Picker("Default zoom", selection: $defaultZoom) {
                        ForEach(PDFReadingState.zoomLevels, id: \.self) { level in
                            Text("\(level)%").tag(level)
                        }
                    }
                    .pickerStyle(.menu)
                    WorkspaceDivider()
                    toggle("Continuous scrolling", isOn: $continuousScrolling)
                    WorkspaceDivider()
                    toggle("Pages side by side", isOn: $sideBySide)
                    WorkspaceDivider()
                    toggle("Automatically refresh changed PDFs", isOn: $autoRefreshPDFs)
                    WorkspaceDivider()
                    toggle("Show numbered comment bubbles", isOn: $showsCommentBubbles)
                }

                VStack(alignment: .leading, spacing: 14) {
                    Text("Text Selection")
                        .fontWeight(.semibold)
                        .accessibilityAddTraits(.isHeader)
                    toggle("Show menu next to selected text", isOn: $showsTextSelectionMenu)
                    WorkspaceDivider()
                    toggle("Show text selection toolbar at the bottom", isOn: $showsTextSelectionToolbar)
                }
            }
            .toggleStyle(.switch)
        case .shortcuts:
            shortcutList
        case .ai:
            Text("ChatGPT connection is not available yet.")
                .foregroundStyle(colors.secondary)
        }
    }

    private func toggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
        }
    }

    private var shortcutList: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(colors.secondary)
                    .accessibilityHidden(true)
                TextField("Search shortcuts", text: $shortcutQuery)
                    .textFieldStyle(.plain)
                    .focused($shortcutSearchFocused)
            }
            .padding(8)
            .background { WorkspaceSurface(kind: .field) }
            .modifier(WorkspaceFocus(focused: shortcutSearchFocused))

            let query = shortcutQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let groups = ShortcutGroup.allCases.map { ($0, $0.entries.filter { $0.matches(query) }) }
            if groups.allSatisfy({ $0.1.isEmpty }) {
                Text("No matching shortcuts.")
                    .foregroundStyle(colors.secondary)
            }

            ForEach(groups, id: \.0) { group, entries in
                if !entries.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(group.rawValue)
                            .fontWeight(.semibold)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(entries, id: \.title) { entry in
                            HStack {
                                Text(entry.title)
                                Spacer()
                                Text(entry.keys)
                                    .monospaced()
                                    .foregroundStyle(colors.secondary)
                            }
                            .accessibilityElement(children: .combine)
                            WorkspaceDivider()
                        }
                    }
                }
            }
        }
    }
}
