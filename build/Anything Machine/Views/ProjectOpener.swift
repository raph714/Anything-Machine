import AppKit
import SwiftUI

extension Notification.Name {
    static let openNodeLink = Notification.Name("openNodeLink")
}

/// Receives project files opened from Finder or the Dock.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        let nodeLinks = urls.filter { $0.scheme == "anythingmachine" }
        let fileURLs = urls.filter { $0.scheme != "anythingmachine" }
        for link in nodeLinks {
            ProjectOpener.shared.openNodeLink(link)
        }
        if !fileURLs.isEmpty {
            ProjectOpener.shared.open(fileURLs)
        }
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

    func openNodeLink(_ url: URL) {
        guard url.scheme == "anythingmachine", url.host == "node" else { return }
        let lineID = url.pathComponents.filter { $0 != "/" }.first ?? ""
        guard !lineID.isEmpty else { return }
        NotificationCenter.default.post(name: .openNodeLink, object: lineID)
    }

    func takePending() -> [URL] {
        defer { pending = [] }
        return pending
    }
}
