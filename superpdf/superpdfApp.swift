//
//  superpdfApp.swift
//  superpdf
//
//  Created by Youssef Abdelrahim on 23.11.26.
//

import SwiftUI

@main
struct superpdfApp: App {
    var body: some Scene {
        WindowGroup("PDF Reader") {
            ContentView()
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
    }
}
