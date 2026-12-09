//
//  GyrusApp.swift
//  Gyrus
//
//  Created by Youssef Abdelrahim on 23.11.26.
//

import SwiftUI

@main
struct GyrusApp: App {
    @State private var didRestoreSession = false

    var body: some Scene {
        WindowGroup("Gyrus") {
            ContentView(didRestoreSession: $didRestoreSession)
        }
        .commands { DocumentCommands() }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
    }
}
