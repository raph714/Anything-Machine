import AppKit
import Observation

/// One file or folder in the project navigator. Folder contents load the first time they're asked for.
final class FileTreeNode: Identifiable {
    let url: URL
    let isDirectory: Bool
    private var loadedChildren: [FileTreeNode]?

    var id: URL { url }
    var name: String { url.lastPathComponent }
    lazy var icon: NSImage = NSWorkspace.shared.icon(forFile: url.path)

    init(url: URL, isDirectory: Bool, children: [FileTreeNode]? = nil) {
        self.url = url
        self.isDirectory = isDirectory
        loadedChildren = children
    }

    var children: [FileTreeNode]? {
        guard isDirectory else { return nil }
        if loadedChildren == nil {
            loadedChildren = Self.contents(of: url).map { FileTreeNode(url: $0.url, isDirectory: $0.isDirectory) }
        }
        return loadedChildren
    }

    /// A fresh copy that re-reads every folder that had been loaded, and leaves the rest to load later.
    func refreshed() -> FileTreeNode {
        guard isDirectory, let loadedChildren else {
            return FileTreeNode(url: url, isDirectory: isDirectory)
        }
        let previous = Dictionary(loadedChildren.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        let children = Self.contents(of: url).map { entry in
            if let old = previous[entry.url.path], old.isDirectory == entry.isDirectory {
                return old.refreshed()
            }
            return FileTreeNode(url: entry.url, isDirectory: entry.isDirectory)
        }
        return FileTreeNode(url: url, isDirectory: true, children: children)
    }

    private static func contents(of url: URL) -> [(url: URL, isDirectory: Bool)] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []

        return urls
            .map { item in
                let values = try? item.resourceValues(forKeys: Set(keys))
                // Packages like .app bundles behave as single files.
                return (item, (values?.isDirectory ?? false) && !(values?.isPackage ?? false))
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 }
                return lhs.0.lastPathComponent.localizedStandardCompare(rhs.0.lastPathComponent) == .orderedAscending
            }
    }
}

/// Everything in the project folder, for the navigator.
@Observable
final class FileTree {
    private(set) var root: FileTreeNode

    init(url: URL) {
        root = FileTreeNode(url: url, isDirectory: true)
    }

    var items: [FileTreeNode] { root.children ?? [] }

    func refresh() {
        root = root.refreshed()
    }
}
