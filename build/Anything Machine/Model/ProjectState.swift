import Foundation

/// The contents of a `.amproj` project file: which folder holds the instructions,
/// build settings, and everything about each line that isn't the instruction text itself.
struct ProjectState: Codable {
    static let formatIdentifier = "anything-machine-project"

    var format = ProjectState.formatIdentifier
    var version = 3
    /// The folder holding the instruction files, relative to the project file.
    var folder = "."
    /// Where the product is built, relative to the instruction folder, or an absolute path.
    var buildFolder = "build"
    /// True for a project whose instructions are waiting to be written from an imported product folder.
    var needsImport = false
    var agent: AgentKind = .claudeCode
    /// Whether the agent may run shell commands (compile, test, install) while building.
    var agentCanRunCommands = true
    /// The model that checks lines against their cases by reading code. Reading mapped code and judging cases is
    /// work a small model does well, and checking costs more than anything else when it runs over the whole tree.
    var reviewModel = "haiku"
    /// What one operation may spend before it stops and waits to be told to carry on. Zero means no limit.
    var budgetUSD = 2.0
    /// Whether a build waits for the author to accept each spec. Off by default: the spec is there to read afterwards,
    /// and a reading that turns out wrong shows up as a bug, which costs a build rather than a wait every time.
    var specsNeedApproval = false
    var files: [String: FileState] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decodeIfPresent(String.self, forKey: .format) ?? ""
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? "."
        buildFolder = try container.decodeIfPresent(String.self, forKey: .buildFolder) ?? "build"
        needsImport = try container.decodeIfPresent(Bool.self, forKey: .needsImport) ?? false
        agent = try container.decodeIfPresent(AgentKind.self, forKey: .agent) ?? .claudeCode
        reviewModel = try container.decodeIfPresent(String.self, forKey: .reviewModel) ?? "haiku"
        budgetUSD = try container.decodeIfPresent(Double.self, forKey: .budgetUSD) ?? 2.0
        specsNeedApproval = try container.decodeIfPresent(Bool.self, forKey: .specsNeedApproval) ?? false
        agentCanRunCommands = try container.decodeIfPresent(Bool.self, forKey: .agentCanRunCommands) ?? true
        files = try container.decodeIfPresent([String: FileState].self, forKey: .files) ?? [:]
    }

    static func decode(from data: Data) throws -> ProjectState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ProjectState.self, from: data)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

struct FileState: Codable {
    /// Every line, including inactive branches, with parents listed before their children.
    var lines: [LineRecord] = []
    /// Version 2 records, keyed by `AMNode.legacyKey`. Only read, to upgrade older project files.
    var legacyNodes: [String: NodeRecord] = [:]
    var legacyBranches: [BranchRecord] = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case lines
        case nodes
        case branches
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lines = try container.decodeIfPresent([LineRecord].self, forKey: .lines) ?? []
        legacyNodes = try container.decodeIfPresent([String: NodeRecord].self, forKey: .nodes) ?? [:]
        legacyBranches = try container.decodeIfPresent([BranchRecord].self, forKey: .branches) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(lines, forKey: .lines)
    }
}

/// One line's saved identity and state.
struct LineRecord: Codable, Equatable {
    /// The line's permanent ID. Editing a line keeps it; a new line gets a new one.
    var id: String
    /// The parent line's ID, or nil for a top-level line.
    var parent: String?
    /// Set on the first line of an inactive branch: the ID of the line it's an alternate to.
    var alternateOf: String?
    var text: String
    var status: NodeStatus
    var issue: String?
    var isBug: Bool?
    var verification: Verification?
    /// Who created this branch and when. Only set on the first line of each branch.
    var createdBy: String?
    var createdAt: Date?
}

/// The result of an agent checking a line against the product.
struct Verification: Codable, Equatable {
    enum Result: String, Codable {
        case passed
        case failed
    }

    var result: Result
    var evidence: String
    var date: Date
    /// The line's own code when this ran. A file changing elsewhere doesn't ask for another check; this code changing does.
    var codeHash: String?

    init(result: Result, evidence: String, date: Date, codeHash: String? = nil) {
        self.result = result
        self.evidence = evidence
        self.date = date
        self.codeHash = codeHash
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Earlier versions had a "manual" result for lines only a person could confirm. Those count as passed.
        result = Result(rawValue: try container.decode(String.self, forKey: .result)) ?? .passed
        evidence = try container.decodeIfPresent(String.self, forKey: .evidence) ?? ""
        date = try container.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        codeHash = try container.decodeIfPresent(String.self, forKey: .codeHash)
    }
}

/// A version 2 line record.
struct NodeRecord: Codable {
    var status: NodeStatus
    var issue: String?
    var files: [String]?
}

/// Version 2 inactive branches for one slot.
struct BranchRecord: Codable {
    var parentKey: String
    var primaryText: String
    var alternates: [String]
}
