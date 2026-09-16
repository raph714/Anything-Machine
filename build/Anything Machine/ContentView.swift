//
//  ContentView.swift
//  Anything Machine
//
//  Created by Raphael DeFranco on 9/13/26.
//

import SwiftUI

/// Each window shows either the welcome screen or one project.
struct ContentView: View {
    @Binding var projectURL: URL?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let projectURL {
                ProjectHost(url: projectURL) { self.projectURL = nil }
                    .id(projectURL)
            } else {
                WelcomeView { url in
                    projectURL = url
                }
            }
        }
        .onAppear {
            ProjectOpener.shared.register(openWindow)
            guard projectURL == nil else { return }
            var pending = ProjectOpener.shared.takePending()
            guard !pending.isEmpty else { return }
            projectURL = pending.removeFirst()
            for url in pending {
                openWindow(value: url)
            }
        }
    }
}
