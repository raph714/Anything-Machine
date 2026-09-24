import Foundation
import Observation

extension Array {
    /// The element at `index`, or nil when there isn't one. Observations and cases can be different lengths.
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// What verification saw the product do, case by case, the last time a line passed.
struct LineSnapshot: Codable, Equatable {
    /// One observation per case in the line's spec, in the same order.
    var observations: [String]
    /// The spec the product was built from when this was seen.
    var specHash: String
    var date: Date
}

/// The snapshots for one instruction file.
struct SnapshotFile: Codable, Equatable {
    var version = 1
    /// Line ID → snapshot.
    var lines: [String: LineSnapshot] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        lines = try container.decodeIfPresent([String: LineSnapshot].self, forKey: .lines) ?? [:]
    }
}

/// What the product was last seen doing, kept so a later check can notice behavior that changed without a line asking
/// for it. Verification is given the recorded observations and says what differs, which is how a build that quietly
/// changed something else gets caught. One JSON file per instruction file under `.anything/snapshot/`.
@Observable
final class SnapshotStore {
    let folder: URL
    private(set) var files: [String: SnapshotFile] = [:]
    private(set) var lastError: String?

    init(folder: URL) {
        self.folder = folder
        reload()
    }

    func reload() {
        var loaded: [String: SnapshotFile] = [:]
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "json" {
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard path.hasPrefix(base),
                      let data = try? Data(contentsOf: url),
                      let file = try? decoder.decode(SnapshotFile.self, from: data)
                else { continue }
                loaded[String(path.dropFirst(base.count).dropLast(".json".count))] = file
            }
        }
        if loaded != files {
            files = loaded
        }
    }

    func entry(for lineID: String, in instructionPath: String) -> LineSnapshot? {
        files[instructionPath]?.lines[lineID]
    }

    func update(_ changes: [(instructionPath: String, lineID: String, snapshot: LineSnapshot?)]) {
        guard !changes.isEmpty else { return }
        var touched = Set<String>()
        for change in changes {
            files[change.instructionPath, default: SnapshotFile()].lines[change.lineID] = change.snapshot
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
            lastError = "Couldn't write the snapshots for \(instructionPath): \(error.localizedDescription)"
        }
    }
}
