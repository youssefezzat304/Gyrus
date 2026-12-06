//
//  GyrusApp.swift
//  Gyrus
//
//  Created by Youssef Abdelrahim on 23.11.26.
//

import SwiftUI

@main
struct GyrusApp: App {
    var body: some Scene {
        WindowGroup("Gyrus") {
            ContentView()
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
    }
}
