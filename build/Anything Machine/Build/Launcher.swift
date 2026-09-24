import Foundation

/// The launcher script, written by the app rather than by an agent whenever the product's kind is recognizable.
/// Starting a product is mechanical: it follows from what's in the build folder, not from what the instructions say.
/// Code the app can derive is code an agent can't get wrong, so only an unfamiliar product still needs a written one.
enum Launcher {
    /// What the build folder holds, as far as starting it goes.
    enum Kind: String {
        case xcodeApp
        case swiftPackage
        case nodePackage
        case pythonProgram
        case staticSite

        var label: String {
            switch self {
            case .xcodeApp: "an Xcode app"
            case .swiftPackage: "a Swift package"
            case .nodePackage: "a Node package"
            case .pythonProgram: "a Python program"
            case .staticSite: "a web page"
            }
        }
    }

    /// The kind of product in `folder`, or nil when nothing familiar is there.
    static func kind(of folder: URL) -> Kind? {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        if names.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) { return .xcodeApp }
        if names.contains("Package.swift") { return .swiftPackage }
        if names.contains("package.json") { return .nodePackage }
        if names.contains("main.py") || names.contains("pyproject.toml") { return .pythonProgram }
        if names.contains("index.html") { return .staticSite }
        return nil
    }

    /// The script that starts the product in `folder`, or nil when its kind isn't recognizable.
    /// It runs with the build folder as its working directory and no terminal, and what it prints goes to the log.
    static func script(for folder: URL, named name: String) -> String? {
        guard let kind = kind(of: folder) else { return nil }
        let header = """
        #!/bin/zsh
        # Written by Anything Machine, which recognized \(kind.label) in the build folder.
        # It runs with the build folder as its working directory, so it starts there.
        set -e

        """

        switch kind {
        case .xcodeApp:
            return header + """
            APP=$(find "$HOME/Library/Developer/Xcode/DerivedData" -maxdepth 5 -type d -name "*.app" -path "*/Build/Products/*" 2>/dev/null \\
              | grep -iF "\(name)" \\
              | while read -r candidate; do echo "$(stat -f '%m' "$candidate") $candidate"; done \\
              | sort -rn | head -1 | cut -d' ' -f2-)
            if [ -z "$APP" ]; then
              echo "No built app found. Build the Xcode project first."
              exit 1
            fi
            echo "Opening $APP"
            open "$APP"
            """
        case .swiftPackage:
            return header + """
            swift build
            open -a Terminal "$(pwd)"
            swift run
            """
        case .nodePackage:
            return header + """
            if [ ! -d node_modules ]; then npm install; fi
            npm start
            """
        case .pythonProgram:
            return header + """
            if [ -d .venv ]; then source .venv/bin/activate; fi
            python3 main.py
            """
        case .staticSite:
            return header + """
            open index.html
            """
        }
    }

    /// Writes the launcher for `folder` and makes it executable. Returns what kind it recognized, or nil when it
    /// recognized nothing, in which case an agent writes the launcher instead.
    @discardableResult
    static func write(for folder: URL, named name: String, to url: URL) -> Kind? {
        guard let kind = kind(of: folder), let script = script(for: folder, named: name) else { return nil }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return kind
        } catch {
            return nil
        }
    }
}
