//
//  GyrusApp.swift
//  Gyrus
//
//  Created by Youssef Abdelrahim on 23.11.26.
//

import SwiftUI

@main
struct GyrusApp: App {
    @NSApplicationDelegateAdaptor(RecoveryLifecycle.self) private var lifecycle
    @State private var didRestoreSession = false
    @AppStorage("appAppearance") private var appearance: AppAppearance = .system

    var body: some Scene {
        WindowGroup("Gyrus") {
            ContentView(didRestoreSession: $didRestoreSession)
                .preferredColorScheme(appearance.colorScheme)
        }
        .commands {
            DocumentCommands()
            CommandGroup(replacing: .systemServices) {}
            CommandGroup(replacing: .appVisibility) {}
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView()
                .preferredColorScheme(appearance.colorScheme)
        }
        .windowResizability(.contentSize)
    }
}
