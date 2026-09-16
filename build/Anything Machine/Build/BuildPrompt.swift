import Foundation

/// One line in an agent's report.
struct ReportedLine: Decodable {
    var id: String
    var result: String
    var issue: String?
    var evidence: String?
    var code: [CodeLocation]?
    /// Older reports listed whole files instead of code locations.
    var files: [String]?

    var locations: [CodeLocation]? {
        code ?? files.map { $0.map { CodeLocation(file: $0) } }
    }
}

/// What an agent reports when a build, verification or check finishes.
struct AgentReport: Decodable {
    var summary: String?
    var nodes: [ReportedLine]

    private enum CodingKeys: String, CodingKey { case summary, nodes }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        nodes = try container.decodeIfPresent([ReportedLine].self, forKey: .nodes) ?? []
    }

    static func read(from url: URL) -> AgentReport? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AgentReport.self, from: data)
    }

    /// Finds the JSON object in an agent's reply, which may be wrapped in prose or a code fence.
    static func parse(message: String) -> AgentReport? {
        guard let start = message.firstIndex(of: "{"),
              let end = message.lastIndex(of: "}"),
              start < end
        else { return nil }
        return try? JSONDecoder().decode(AgentReport.self, from: Data(message[start...end].utf8))
    }
}

/// Pieces shared by every prompt.
enum AnythingMachinePrompt {
    static let howProjectsWork = """
    ## How Anything Machine projects work

    The source code of an Anything Machine project is a set of natural-language instruction files (`.am`). Each line is a node: a definition or an instruction. Indented lines are children. A child refines its parent and inherits the context of every line above it. The instructions are the only source of truth.

    The code is a build product, like a compiled binary. The author never reads or edits it. They change the instructions and build again.

    Every line has a permanent ID. Editing a line keeps its ID, and a new line gets a new one.
    """

    /// Every instruction file, each line shown as `[id status] text`.
    static func outlines(_ project: Project, only paths: Set<String>? = nil) -> String {
        let files = project.files.filter { paths?.contains($0.relativePath) ?? true }.map { file in
            var lines: [String] = []
            func walk(_ node: AMNode, level: Int) {
                let status = node.status == .implemented ? "implemented" : "unimplemented"
                lines.append(String(repeating: "\t", count: level) + "[\(node.lineID) \(status)] \(node.text)")
                for child in node.children { walk(child, level: level + 1) }
            }
            for child in file.root.children { walk(child, level: 0) }
            let body = lines.isEmpty ? "(empty file)" : lines.joined(separator: "\n")
            return "### \(file.relativePath)\n\n```\n\(body)\n```"
        }
        return """
        ## The instructions

        Every line is shown as `[id status] text`, indented with tabs.

        \(files.joined(separator: "\n\n"))
        """
    }

    static func map(_ project: Project) -> String {
        """
        ## The map

        `\(project.map.folder.path)` links instruction lines to the product code that implements them, with one JSON file per instruction file (`build.am.json` for `build.am`). In each file, `lines` maps a line ID to `builtText`, the line's text when its code was last built, and `code`, a list of locations. Use it to find the code for a line, or the lines behind a file. Don't edit the map; the app updates it from your report.
        """
    }

    static let codeFormat = """
    Each code location is `{ "file": "path relative to the build folder", "symbol": "type, function or section", "startLine": 10, "endLine": 42, "note": "optional" }`. Name the specific types, functions or sections that implement the line, not just whole files. `symbol`, `startLine`, `endLine` and `note` are optional, but give them whenever they apply.
    """

    /// Agents re-read the whole conversation on every step, so each extra step and every file read costs more than the last.
    static let workEfficiently = """
    ## Work efficiently

    Every step re-reads everything before it, so each file you open is paid for again on every later step.

    - Go straight to the code the map names. Don't list directories or search the whole product first.
    - Search with Grep only when the map has nothing for a line, and read only the part you need.
    - When you need several files, read them together in one step instead of one after another.
    - Never read the same file twice; you already have it.
    - Make all the edits to one file in a single step.
    - Keep your reasoning brief: decide, then move on.
    """

    /// Points a focused run at the code the map already knows about.
    static func startHere(_ lines: [InstructionLine], project: Project) -> String {
        let located = lines.flatMap { line -> [String] in
            let entry = project.map.entry(for: line.node.lineID, in: line.file.relativePath)
            return (entry?.code ?? []).map(\.summary)
        }
        guard !located.isEmpty else {
            return """
            ## Start here

            The map has no code for this line yet. Find the smallest place it belongs with one search, and work from there.
            """
        }
        return """
        ## Start here

        The map says this work lives in:

        \(Set(located).sorted().map { "- \($0)" }.joined(separator: "\n"))

        Open those first and work from them. Only look further if they turn out not to explain the behavior.
        """
    }

    /// A bulleted line with what the map knows about it.
    static func describe(_ line: InstructionLine, project: Project) -> String {
        var text = "- `\(line.node.lineID)` \(line.node.text)"
        if let entry = project.map.entry(for: line.node.lineID, in: line.file.relativePath) {
            if entry.builtText != line.node.text {
                text += "\n  - Changed from: \(entry.builtText)"
            }
            if !entry.code.isEmpty {
                text += "\n  - Its code: " + entry.code.map(\.summary).joined(separator: "; ")
            }
        } else {
            text += "\n  - No code mapped yet"
        }
        return text
    }
}

enum BuildPrompt {
    /// `focused` is a build of particular lines rather than everything that changed. It gets a smaller prompt:
    /// only the instruction files those lines live in, and the code the map already points at.
    static func make(project: Project, targets: [InstructionLine], removed: [RemovedLine], focused: Bool = false) -> String {
        let workspace = project.buildIsProjectFolder
            ? """
            Your current working directory is the project folder, and the code already in it is the product. The instruction files and the project file `\(project.fileURL.lastPathComponent)` live alongside the code. Change the code in place. Never modify, move or delete the `.am` files, the project file, or the `.anything` folder, apart from the files this prompt asks you to write.
            """
            : """
            Your current working directory is the build folder, which holds the product. Write all code there, and nowhere else. Never modify the project's `.am` instruction files.
            """

        let whatToBuild: String
        if targets.isEmpty && removed.isEmpty {
            whatToBuild = "No lines changed, but the launcher at `\(project.runScriptURL.path)` is missing. Only write the launcher."
        } else if targets.isEmpty {
            whatToBuild = "No lines were added or changed. Only remove the code for the removed lines below."
        } else {
            whatToBuild = """
            These lines are new or changed since the last build:

            \(targets.map { AnythingMachinePrompt.describe($0, project: project) }.joined(separator: "\n"))

            Implement them. When a line changed, update or remove the code it already has so the product matches the new text, instead of adding new code next to the old behavior. Lines marked `implemented` were built before. Treat them as context, and change their code only when the new lines require it.
            """
        }

        let removedSection = removed.isEmpty ? "" : """

        ## Lines that were removed

        These lines were deleted from the instructions or replaced by another branch. Remove the code they owned, unless a line that still exists relies on it, and report each one with the result `removed`.

        \(removed.map { line in
            let code = line.entry.code.isEmpty ? "no code mapped" : line.entry.code.map(\.summary).joined(separator: "; ")
            return "- `\(line.lineID)` (in \(line.instructionPath)) \(line.entry.builtText)\n  - Its code: \(code)"
        }.joined(separator: "\n"))

        """

        return """
        You are the build system for "\(project.name)", an Anything Machine project.

        \(AnythingMachinePrompt.howProjectsWork)

        ## Your workspace

        \(workspace)

        Everything the product saves or runs on this computer belongs inside your working directory too: data files, settings, caches, databases and virtual environments. Don't write to the user's home folder or anywhere else.

        - Choose whatever languages, frameworks and structure best satisfy the instructions, unless the instructions say otherwise.
        - The folder may already contain code from earlier builds. Change it incrementally and keep what still matches the instructions.

        \(AnythingMachinePrompt.workEfficiently)

        \(AnythingMachinePrompt.outlines(project, only: focused ? Set(targets.map(\.file.relativePath)) : nil))

        \(AnythingMachinePrompt.map(project))

        ## What to build now

        \(whatToBuild)
        \(focused ? "\n" + AnythingMachinePrompt.startHere(targets, project: project) + "\n" : "")
        \(removedSection)
        ## Unclear or conflicting lines

        If a line is too vague to implement, or it conflicts with another line, don't guess. Report an issue for it with one short, specific question the author can answer by editing the instructions.

        ## Running

        Create or update the executable launcher script at `\(project.runScriptURL.path)`. It lives outside the product on purpose, so don't put a copy in the product. The author's Build and Run button runs it with your working directory as its current directory, without a terminal, and shows what it prints in a read-only log.

        The launcher must start the product in a way that satisfies all nodes in the project. Read the full instruction tree to understand what the product is and how it should run, then choose a launch method that fulfills every node. For example, a command-line program opens in a Terminal window where the person can use it, a Mac app launches as an app, and a website starts its server and opens in the browser. These are only examples. Let the project's own nodes determine what the launcher does.

        ## Done means it works

        A line is implemented only when the product really does what the line says, the way the author will use it. Don't fake behavior or work around a limitation, for example by piping in input the person is supposed to type. If something can't be done, report an issue for that line instead. Build and test what you can before you finish. A separate verification run checks each line afterwards.

        ## Report

        When you are done, write this report to `\(project.reportURL.path)`:

        ```json
        {
          "summary": "One or two sentences about what changed.",
          "nodes": [
            { "id": "a1b2c3d4", "result": "implemented", "code": [{ "file": "Sources/App.swift", "symbol": "AppModel.load()", "startLine": 12, "endLine": 40 }] },
            { "id": "e5f6a7b8", "result": "issue", "issue": "Short question for the author." },
            { "id": "c9d0e1f2", "result": "removed" }
          ]
        }
        ```

        \(AnythingMachinePrompt.codeFormat)

        Include one entry for every line under "What to build now" and every removed line. For each implemented line, list all of its code as it is now; that replaces what the map had. You may also include other implemented lines whose code you moved or changed, with their new locations.
        """
    }
}

/// Asks the agent to review lines for problems before anything is built. It writes nothing.
enum CheckPrompt {
    static func make(project: Project, targets: [InstructionLine]) -> String {
        """
        You are checking the instructions of "\(project.name)", an Anything Machine project, before anything is built.

        \(AnythingMachinePrompt.howProjectsWork)

        ## Your task

        Review the lines under "Lines to check", with the rest of the instructions as context, the way a compiler checks source code before building it. Don't create, change or delete any file. You may read the product in `\(project.buildURL.path)` to understand what already exists.

        Report an issue for a line when it:
        - is too vague to build without guessing
        - contradicts another line
        - relies on something the instructions never describe
        - can't be built as written

        Lines that are clear enough to build are `ok`. Don't report style preferences. Most lines can be checked from the instructions alone, so only read the product when a line depends on it.

        \(AnythingMachinePrompt.workEfficiently)

        \(AnythingMachinePrompt.outlines(project))

        \(AnythingMachinePrompt.map(project))

        ## Lines to check

        \(targets.map { AnythingMachinePrompt.describe($0, project: project) }.joined(separator: "\n"))

        ## Report

        Your final message must be only this JSON, with one entry for every line under "Lines to check":

        ```json
        {
          "nodes": [
            { "id": "a1b2c3d4", "result": "ok" },
            { "id": "e5f6a7b8", "result": "issue", "issue": "One short, specific question the author can answer by editing the instructions." }
          ]
        }
        ```
        """
    }
}

/// Asks a separate agent run to prove lines against the product.
enum VerificationDepth {
    /// Decide from the code. Cheap, and used for Verify.
    case review
    /// Use the product. Used right after a build, for the lines it just built.
    case exercise
}

enum VerifyPrompt {
    /// Lines per verification run. Smaller runs keep each conversation short and each report small,
    /// and results are saved after every run.
    static let batchSize = 30

    /// Groups lines by instruction file, in order, then splits each group into runs of at most `batchSize` lines.
    static func batches(for lines: [InstructionLine]) -> [[InstructionLine]] {
        var groups: [(path: String, lines: [InstructionLine])] = []
        for line in lines {
            if let index = groups.firstIndex(where: { $0.path == line.file.relativePath }) {
                groups[index].lines.append(line)
            } else {
                groups.append((line.file.relativePath, [line]))
            }
        }
        return groups.flatMap { group in
            stride(from: 0, to: group.lines.count, by: batchSize).map { start in
                Array(group.lines[start..<min(start + batchSize, group.lines.count)])
            }
        }
    }

    static func make(project: Project, lines: [InstructionLine], depth: VerificationDepth) -> String {
        let evidence = switch depth {
        case .review:
            "For each line below, decide from the code whether the product does what the line says. Read the code that implements it, and run the product's existing tests only if they're quick. Don't build or launch the product. Report `passed` when the code clearly does what the line says, and `failed` when it doesn't, or when no code implements it."
        case .exercise:
            "For each line below, find out whether the product does what the line says, the way the author will use it. Use the strongest evidence you can get: use the running product first, then run tests, and read the code only as a last resort. Never report a pass you didn't see."
        }

        return """
        You are verifying "\(project.name)", an Anything Machine project: proving whether the product really does what its instructions say.

        \(AnythingMachinePrompt.howProjectsWork)

        ## Your workspace

        Your current working directory is the build folder, which holds the product. Don't create, change or delete any product file. Put any scratch files you need in `\(project.verifyScratchURL.path)`. If it exists, the launcher at `\(project.runScriptURL.path)` starts the product.

        ## Lines to verify

        \(evidence)

        \(lines.map { AnythingMachinePrompt.describe($0, project: project) }.joined(separator: "\n"))

        \(AnythingMachinePrompt.workEfficiently)

        \(AnythingMachinePrompt.outlines(project, only: Set(lines.map(\.file.relativePath))))

        \(AnythingMachinePrompt.map(project))

        ## Report

        Write this report to `\(project.verifyReportURL.path)`:

        ```json
        {
          "nodes": [
            { "id": "a1b2c3d4", "result": "passed", "evidence": "One sentence on what you saw.", "code": [{ "file": "Sources/App.swift", "symbol": "AppModel.load()" }] },
            { "id": "e5f6a7b8", "result": "failed", "evidence": "What happened instead." }
          ]
        }
        ```

        Every line gets `passed` or `failed`. A line about how something looks or feels is judged from what the product and its code show, and passes unless something is clearly wrong. Include one entry for every line under "Lines to verify". For each passed line, list the code that implements it as it is now.

        \(AnythingMachinePrompt.codeFormat)
        """
    }
}

/// Asks the agent to describe an existing product folder as instructions.
enum ImportPrompt {
    static func make(project: Project) -> String {
        let product = project.buildIsProjectFolder
            ? "The product to describe is everything in your current working directory, the project folder, including subfolders."
            : "The product to describe is in `\(project.state.buildFolder)`, including its subfolders. Your current working directory is the project folder."

        let placement = project.buildIsProjectFolder
            ? "Write the `.am` files in the project folder, alongside the product."
            : "Write the `.am` files in the project folder, never inside `\(project.state.buildFolder)`."

        return """
        You are importing an existing product into "\(project.name)", an Anything Machine project.

        \(AnythingMachinePrompt.howProjectsWork)

        ## Your task

        \(product) Read it and write a set of `.am` instruction files that fully describes it: what it is, what it does, how it behaves, and what it's built with. Someone building from only these instructions should end up with the same product.

        \(placement) The product's files stay exactly where they are. Don't change, move or delete any existing file. Only create `.am` files.

        Skip dependency, generated and version-control folders, like `node_modules`, `.git`, build outputs and caches, but do describe the dependencies the product relies on. Ignore the project file `\(project.fileURL.lastPathComponent)` and the `.anything` folder.

        ## Writing instructions

        - Each line is one definition or instruction, in plain English.
        - Indent a child with one tab per level. A child refines its parent.
        - Keep each line under \(AMNode.maxLength) characters. Split bigger ideas into children.
        - Describe what the product does and the decisions behind it, not the code line by line. Name languages, frameworks, file formats and structure where they matter.
        - Organize the instructions the way the product is organized. A small product can be one `main.am`. A larger one can use several files, in the project folder or in subfolders of it that mirror the product's structure, named for what they cover.

        When you're done, reply with a short summary of the files you wrote.
        """
    }
}
