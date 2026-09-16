//
//  Anything_MachineApp.swift
//  Anything Machine
//
//  Created by Raphael DeFranco on 9/13/26.
//

import SwiftUI

@main
struct Anything_MachineApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(for: URL.self) { $projectURL in
            ContentView(projectURL: $projectURL)
        }
        .commands { AppCommands() }

        Settings {
            Form {
                AgentsSection()
            }
            .formStyle(.grouped)
            .frame(width: 480, height: 220)
        }
    }
}
