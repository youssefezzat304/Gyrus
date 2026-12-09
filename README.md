# Gyrus

A native macOS PDF and image reader and annotation app built with SwiftUI, AppKit, and PDFKit.

## Source organization

The app uses feature folders, shared document models, and reusable UI components. These are real directories, mirrored automatically in Xcode by its filesystem-synchronized `Gyrus` source group. They remain part of a single app target.

```text
Gyrus/
├── App/                         # App entry point, root composition, and window orchestration
├── Core/
│   └── Documents/               # Opened/recent documents, image packages, and reading state
├── Features/
│   ├── Home/                    # Recent-document gallery and Home screen
│   ├── Conversion/              # Conversion UI and implementation
│   └── Workspace/
│       ├── WorkspaceView.swift   # Workspace composition, toolbars, and sidebar layout
│       ├── Annotations/         # Drawing, markup, editors, and annotation controls
│       ├── Comments/            # Comment UI, Markdown, and syntax highlighting
│       ├── Files/               # Folder browsing, access, and favorites
│       ├── Navigation/          # Open-document navigation history
│       ├── Outline/             # PDF outline tree and search
│       ├── Reader/              # PDFKit canvas integration
│       └── Search/              # Document search indexing and results
├── Shared/
│   ├── Appearance/              # Adaptive colors, surfaces, focus, and button treatments
│   └── Components/              # Reusable buttons and scrollbar integration
└── Resources/                   # Asset catalog and bundled Prism JavaScript

Tests/
├── DocumentNavigationHistory/   # Pure navigation-history regression checks
├── WorkspaceAppearanceRegression/ # Hosted UI, Home, and editing checks
├── ImageDocuments/              # Image decoding, annotations, save/export, and mixed panes
└── run-workspace-appearance.sh
```