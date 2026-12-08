# Gyrus

A native macOS PDF reader and annotation app built with SwiftUI, AppKit, and PDFKit.

## Source organization

The app uses feature folders, shared document models, and reusable UI components. These are real directories, mirrored automatically in Xcode by its filesystem-synchronized `Gyrus` source group. They remain part of a single app target.

```text
Gyrus/
├── App/                         # App entry point, root composition, and window orchestration
├── Core/
│   └── Documents/               # Opened/recent PDFs and persisted reading state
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
└── run-workspace-appearance.sh
```

Place new feature-specific code next to its owning feature. Put document models shared across features in `Core/Documents`, and genuinely reusable UI in `Shared`. Keep small private view helpers with their owning view; extract them when they become shared. Keep bundled assets under `Resources`. Folder organization does not impose separate Swift modules or change access control.

## Build and verification

Open `Gyrus.xcodeproj` in Xcode and run the `Gyrus` scheme, or build from the repository root:

```sh
xcodebuild -project Gyrus.xcodeproj -scheme Gyrus -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

Run the hosted appearance and interaction checks (optionally provide an output directory for screenshots):

```sh
Tests/run-workspace-appearance.sh /tmp/gyrus-appearance-artifacts
```

The runner discovers Swift sources recursively and excludes the app entry point. Run the independent navigation checks with:

```sh
swiftc Gyrus/Features/Workspace/Navigation/DocumentNavigationHistory.swift Tests/DocumentNavigationHistory/main.swift -o /tmp/gyrus-navigation-tests
/tmp/gyrus-navigation-tests
```
