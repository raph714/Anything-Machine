import AppKit
import SwiftUI

/// Receives project files opened from Finder or the Dock.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        ProjectOpener.shared.open(urls)
    }
}

/// Routes opened project files into windows. Files that arrive before any window exists wait until one does.
final class ProjectOpener {
    static let shared = ProjectOpener()

    private var pending: [URL] = []
    private var openWindow: OpenWindowAction?

    func register(_ action: OpenWindowAction) {
        openWindow = action
    }

    func open(_ urls: [URL]) {
        guard let openWindow else {
            pending += urls
            return
        }
        for url in urls {
            openWindow(value: url)
        }
    }

    func takePending() -> [URL] {
        defer { pending = [] }
        return pending
    }
}
