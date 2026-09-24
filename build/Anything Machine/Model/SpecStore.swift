import CryptoKit
import Foundation
import Observation

/// What one line means, worked out from the instructions alone before any code is written.
struct LineSpec: Codable, Equatable {
    /// What the product does for this line, in plain sentences.
    var behavior: [String]
    /// The situations the line covers, each one checkable against the running product.
    var cases: [String]
    /// The line and its context when this was written. A different hash means the spec is out of date.
    var sourceHash: String
    var date: Date
    /// When the author accepted this reading of the line. Nothing is built from a spec they haven't accepted.
    var approvedDate: Date?

    var isApproved: Bool { approvedDate != nil }

    /// What the code is built from: the behavior and cases, and nothing else. Code stays as it is while this matches.
    var hash: String {
        let data = Data((behavior + ["--"] + cases).joined(separator: "\u{1}").utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The specs for one instruction file.
struct SpecFile: Codable, Equatable {
    var version = 1
    /// Line ID → spec.
    var lines: [String: LineSpec] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        lines = try container.decodeIfPresent([String: LineSpec].self, forKey: .lines) ?? [:]
    }
}

/// What each line means, between the instructions and the code. A spec is written from the instructions alone, with no
/// access to the product, and the author sees it before anything is built. The build then implements the spec's cases,
/// and verification checks those same cases, so "implemented" means the cases hold rather than that an agent said so.
/// One JSON file per instruction file under `.anything/spec/`, like the map.
@Observable
final class SpecStore {
    let folder: URL
    /// Instruction file path → its specs.
    private(set) var files: [String: SpecFile] = [:]
    private(set) var lastError: String?

    /// Bumped when the spec format or what a spec must contain changes, so every spec is written again.
    static let version = 1

    init(folder: URL) {
        self.folder = folder
        reload()
    }

    func reload() {
        var loaded: [String: SpecFile] = [:]
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        if let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "json" {
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                guard path.hasPrefix(base),
                      let data = try? Data(contentsOf: url),
                      let file = try? decoder.decode(SpecFile.self, from: data)
                else { continue }
                loaded[String(path.dropFirst(base.count).dropLast(".json".count))] = file
            }
        }
        if loaded != files {
            files = loaded
        }
    }

    func entry(for lineID: String, in instructionPath: String) -> LineSpec? {
        files[instructionPath]?.lines[lineID]
    }

    /// Marks specs as accepted by the author, so the next build can use them.
    func approve(_ lines: [(instructionPath: String, lineID: String)], on date: Date = Date()) {
        let changes = lines.compactMap { line -> (instructionPath: String, lineID: String, spec: LineSpec?)? in
            guard var spec = entry(for: line.lineID, in: line.instructionPath), !spec.isApproved else { return nil }
            spec.approvedDate = date
            return (line.instructionPath, line.lineID, spec)
        }
        update(changes)
    }

    /// Records or clears specs and writes the changed files.
    func update(_ changes: [(instructionPath: String, lineID: String, spec: LineSpec?)]) {
        guard !changes.isEmpty else { return }
        var touched = Set<String>()
        for change in changes {
            files[change.instructionPath, default: SpecFile()].lines[change.lineID] = change.spec
            touched.insert(change.instructionPath)
        }
        for instructionPath in touched {
            if files[instructionPath]?.lines.isEmpty == true {
                files[instructionPath] = nil
            }
            write(instructionPath)
        }
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: folder)
        files = [:]
    }

    /// The hash of everything a spec is written from: the line, the lines it sits under, and the lines that refine it.
    /// Editing any of them makes the spec stale, because the line means something different in that new context.
    static func sourceHash(of node: AMNode) -> String {
        var parts = [node.path.joined(separator: "\u{1}")]
        parts += node.children.map(\.text)
        parts.append("v\(version)")
        let data = Data(parts.joined(separator: "\u{2}").utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func write(_ instructionPath: String) {
        let url = folder.appending(path: instructionPath + ".json")
        do {
            guard let file = files[instructionPath] else {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                return
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(file).write(to: url, options: .atomic)
            lastError = nil
        } catch {
            lastError = "Couldn't write the specs for \(instructionPath): \(error.localizedDescription)"
        }
    }
}
