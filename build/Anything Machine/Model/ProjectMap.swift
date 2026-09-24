import CryptoKit
import Foundation
import Observation

/// Where part of a line's code lives in the product.
struct CodeLocation: Codable, Hashable {
    /// Path relative to the build folder.
    var file: String
    /// The type, function or section, when there is one.
    var symbol: String?
    var startLine: Int?
    var endLine: Int?
    /// Why this code belongs to the line, when that isn't obvious from the code.
    var note: String?

    var summary: String {
        var text = file
        if let symbol { text += " › \(symbol)" }
        if let startLine {
            text += endLine.map { " (lines \(startLine)–\($0))" } ?? " (line \(startLine))"
        }
        return text
    }
}

/// What the map knows about one line.
struct MapEntry: Codable, Equatable {
    /// The line's text when its code was last built or verified. A different current text means the line was edited.
    var builtText: String
    var code: [CodeLocation]
    /// The spec this code was built from. A different hash means the line means something else now, so it needs building
    /// again. A line whose text changed but whose spec came out the same keeps this hash, and isn't rebuilt.
    var specHash: String?
    /// What this line's code offers the rest of the product: the names other lines are meant to use. A build working on
    /// another line uses these and leaves them alone, so one line's work can't quietly reshape another's.
    var interface: [String]?
}

/// The map for one instruction file.
struct MapFile: Codable, Equatable {
    var version = 1
    /// Line ID → entry.
    var lines: [String: MapEntry] = [:]
    /// SHA-256 of each product file the entries point at, when the map was last written.
    var fingerprints: [String: String] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        lines = try container.decodeIfPresent([String: MapEntry].self, forKey: .lines) ?? [:]
        fingerprints = try container.decodeIfPresent([String: String].self, forKey: .fingerprints) ?? [:]
    }
}

/// A line the map still has code for, but that no longer exists on a primary branch.
struct RemovedLine: Identifiable {
    let instructionPath: String
    let lineID: String
    let entry: MapEntry

    var id: String { "\(instructionPath)#\(lineID)" }
}

/// The layer between instructions and product code. For every built line it records the line's text when it was built
/// and where its code lives, in one JSON file per instruction file under `.anything/map/` (for example `build.am.json`).
/// Agents read it to go from a line to its code and back, and the app updates it from build and verification reports.
@Observable
final class ProjectMap {
    let folder: URL
    /// Instruction file path → its map.
    private(set) var files: [String: MapFile] = [:]
    private(set) var lastError: String?

    init(folder: URL) {
        self.folder = folder
        reload()
    }

    func reload() {
        var loaded: [String: MapFile] = [:]
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        if let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "json" {
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard path.hasPrefix(base),
                      let data = try? Data(contentsOf: url),
                      let map = try? JSONDecoder().decode(MapFile.self, from: data)
                else { continue }
                let instructionPath = String(path.dropFirst(base.count).dropLast(".json".count))
                loaded[instructionPath] = map
            }
        }
        if loaded != files {
            files = loaded
        }
    }

    func url(for instructionPath: String) -> URL {
        folder.appending(path: instructionPath + ".json")
    }

    func entry(for lineID: String, in instructionPath: String) -> MapEntry? {
        files[instructionPath]?.lines[lineID]
    }

    /// Records or clears entries, refreshes fingerprints for the files they point at, and writes the changed map files.
    func update(_ changes: [(instructionPath: String, lineID: String, entry: MapEntry?)], buildURL: URL) {
        guard !changes.isEmpty else { return }
        var touched = Set<String>()
        for change in changes {
            files[change.instructionPath, default: MapFile()].lines[change.lineID] = change.entry
            touched.insert(change.instructionPath)
        }
        for instructionPath in touched {
            guard var map = files[instructionPath] else { continue }
            if map.lines.isEmpty {
                files[instructionPath] = nil
            } else {
                let referenced = Set(map.lines.values.flatMap { $0.code.map(\.file) })
                map.fingerprints = Dictionary(uniqueKeysWithValues: referenced.compactMap { path in
                    Self.fingerprint(of: buildURL.appending(path: path)).map { (path, $0) }
                })
                files[instructionPath] = map
            }
            write(instructionPath)
        }
    }

    /// Every line that says what it offers the rest of the product, as `name — the line's text`.
    func declaredInterfaces() -> [String] {
        files.values
            .flatMap { file in
                file.lines.values.flatMap { entry in
                    (entry.interface ?? []).map { "\($0) — \(entry.builtText)" }
                }
            }
            .sorted()
    }

    /// Every line whose code includes a product file.
    func lines(forProductFile productPath: String) -> [(instructionPath: String, lineID: String, builtText: String, locations: [CodeLocation])] {
        files.flatMap { instructionPath, map in
            map.lines.compactMap { lineID, entry in
                let locations = entry.code.filter { $0.file == productPath }
                return locations.isEmpty ? nil : (instructionPath, lineID, entry.builtText, locations)
            }
        }
        .sorted { ($0.instructionPath, $0.builtText) < ($1.instructionPath, $1.builtText) }
    }

    /// True when a product file changed since the map last recorded it, so its mapped locations may be out of date.
    func isStale(productFile productPath: String, buildURL: URL) -> Bool {
        let recorded = files.values.compactMap { $0.fingerprints[productPath] }
        guard !recorded.isEmpty else { return false }
        let current = Self.fingerprint(of: buildURL.appending(path: productPath))
        return recorded.contains { $0 != current }
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: folder)
        files = [:]
    }

    private func write(_ instructionPath: String) {
        let url = url(for: instructionPath)
        do {
            guard let map = files[instructionPath] else {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                return
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(map).write(to: url, options: .atomic)
            lastError = nil
        } catch {
            lastError = "Couldn't write the map for \(instructionPath): \(error.localizedDescription)"
        }
    }

    /// A fingerprint of the code a line owns: the lines inside each of its locations, or a whole file when a location
    /// names no range. Code elsewhere in the same file can change without changing this.
    static func codeHash(of locations: [CodeLocation], buildURL: URL) -> String? {
        guard !locations.isEmpty else { return nil }
        var parts: [String] = []
        for location in locations.sorted(by: { ($0.file, $0.startLine ?? 0) < ($1.file, $1.startLine ?? 0) }) {
            guard let text = try? String(contentsOf: buildURL.appending(path: location.file), encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: .newlines)
            if let start = location.startLine, let end = location.endLine, start >= 1, start <= end {
                let range = (start - 1)..<min(end, lines.count)
                guard !range.isEmpty else { continue }
                parts.append(lines[range].joined(separator: "\n"))
            } else {
                parts.append(text)
            }
        }
        guard !parts.isEmpty else { return nil }
        return SHA256.hash(data: Data(parts.joined(separator: "\u{1}").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
