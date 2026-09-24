import Foundation

/// One line in an agent's report.
struct ReportedLine: Decodable {
    var id: String
    var result: String
    var issue: String?
    var evidence: String?
    var code: [CodeLocation]?
    /// For a rewritten or removed line, what the build did with each piece of its old code.
    var oldCode: [OldCodeOutcome]?
    /// The names this line's code offers the rest of the product.
    var interface: [String]?
    /// What verification saw for each of the line's cases, in order.
    var observations: [String]?
    /// What the product does differently from the last recorded check, when the line didn't ask for a change.
    var changed: String?
    /// Older reports listed whole files instead of code locations.
    var files: [String]?

    var locations: [CodeLocation]? {
        code ?? files.map { $0.map { CodeLocation(file: $0) } }
    }
}

/// What a build did with one piece of a rewritten or removed line's old code.
struct OldCodeOutcome: Decodable {
    var file: String
    var symbol: String?
    /// `deleted`, `trimmed` (the location stays for other lines, but the old line's part is gone) or `kept`.
    var result: String
    /// Why code was kept: the line that still needs it.
    var reason: String?

    /// Whether this outcome is about `location`. A missing symbol on either side means the whole file.
    func covers(_ location: CodeLocation) -> Bool {
        file == location.file && (symbol == nil || location.symbol == nil || symbol == location.symbol)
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

/// One line's spec, as the spec run reports it: what the product does, and the cases that prove it.
struct ReportedSpec: Decodable {
    var id: String
    var behavior: [String]?
    var cases: [String]?
    /// Set instead when the line can't be specified without guessing.
    var question: String?
}

struct SpecReport: Decodable {
    var nodes: [ReportedSpec]

    static func parse(message: String) -> SpecReport? {
        guard let start = message.firstIndex(of: "{"),
              let end = message.lastIndex(of: "}"),
              start < end
        else { return nil }
        return try? JSONDecoder().decode(SpecReport.self, from: Data(message[start...end].utf8))
    }
}

/// An agent's response to an expand-with-AI request: texts for the new child nodes.
struct ExpandReport {
    var children: [String]

    static func parse(message: String) -> ExpandReport? {
        guard let start = message.firstIndex(of: "{"),
              let end = message.lastIndex(of: "}"),
              start < end
        else { return nil }
        struct Raw: Decodable { var children: [String] }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: Data(message[start...end].utf8)) else { return nil }
        return ExpandReport(children: Array(raw.children.filter { !$0.isEmpty }.prefix(5)))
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

    /// Context every agent run on a project shares: how projects work, the whole instruction tree and the map.
    /// It goes in the system prompt, which the agent's prompt cache keeps across runs, so back-to-back runs read it
    /// from the cache instead of paying to send it again. Anything that differs between runs, like line statuses or
    /// which lines a run is about, belongs in the run's own prompt, or runs stop sharing the cache.
    static func shared(_ project: Project, includingMap: Bool = true) -> String {
        """
        You work on "\(project.name)", an Anything Machine project.

        \(howProjectsWork)

        \(workEfficiently)

        \(includingMap ? map(project) + "\n\n" : "")\(outlines(project))
        """
    }

    /// Every instruction file, each line shown as `[id] text`. Statuses change with every build, so they're left out.
    static func outlines(_ project: Project) -> String {
        let files = project.files.map { file in
            var lines: [String] = []
            func walk(_ node: AMNode, level: Int) {
                lines.append(String(repeating: "\t", count: level) + "[\(node.lineID)] \(node.text)")
                for child in node.children { walk(child, level: level + 1) }
            }
            for child in file.root.children { walk(child, level: 0) }
            let body = lines.isEmpty ? "(empty file)" : lines.joined(separator: "\n")
            return "### \(file.relativePath)\n\n```\n\(body)\n```"
        }
        return """
        ## The instructions

        Every line is shown as `[id] text`, indented with tabs.

        \(files.joined(separator: "\n\n"))
        """
    }

    /// The IDs of lines that haven't been built, in the order they appear.
    static func unbuilt(_ project: Project) -> String {
        var ids: [String] = []
        for file in project.files {
            file.root.forEach { node in
                if !node.isRoot, node.status != .implemented { ids.append("`\(node.lineID)`") }
            }
        }
        return """
        ## Lines not built yet

        \(ids.isEmpty ? "None." : ids.joined(separator: ", "))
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
    """

    /// Points a focused run at the code the map already knows about. A rewritten line's old code isn't a place to start:
    /// it's listed for deletion instead.
    static func startHere(_ lines: [InstructionLine], project: Project) -> String {
        let located = lines.flatMap { line -> [String] in
            guard let entry = project.map.entry(for: line.node.lineID, in: line.file.relativePath),
                  entry.builtText == line.node.text
            else { return [] }
            return entry.code.map(\.summary)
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

    /// A line's spec: what the product does and the cases that prove it, indented under the line.
    /// With `lastSeen`, each case also carries what the last check saw, so this one can say what changed.
    static func spec(_ line: InstructionLine, project: Project, lastSeen: Bool = false) -> String {
        guard let spec = project.spec.entry(for: line.node.lineID, in: line.file.relativePath) else { return "" }
        let snapshot = lastSeen ? project.snapshot.entry(for: line.node.lineID, in: line.file.relativePath) : nil
        var text = ""
        if !spec.behavior.isEmpty {
            text += "\n  - What it does: " + spec.behavior.joined(separator: " ")
        }
        for (index, check) in spec.cases.enumerated() {
            text += "\n  - Case \(index + 1): \(check)"
            if let seen = snapshot?.observations[safe: index], !seen.isEmpty {
                text += "\n    - Last check saw: \(seen)"
            }
        }
        return text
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
        if line.node.isBug, let issue = line.node.issue {
            text += "\n  - Reported bug: \(issue)"
        }
        return text
    }
}

/// Asks the agent what each line means, from the instructions alone. It never sees the product, so a line's spec can't
/// be shaped by code that already exists. The author reads the spec before anything is built, the build implements its
/// cases, and verification checks those same cases.
enum SpecPrompt {
    static func make(project: Project, lines: [InstructionLine]) -> String {
        """
        You are writing the spec for lines of "\(project.name)", an Anything Machine project, before any code exists.

        ## Your task

        For each line below, say what the product does, in a way the author can recognise and an agent can check. Work only from the instructions: the line, the lines it sits under, and the lines that refine it. You have no access to the product, and what it happens to do today doesn't decide what the line means.

        - Write what the product does, not how to build it. No file names, types, functions or frameworks.
        - Then list the cases the line covers. A case is one situation and what the product does in it, specific enough that someone using the product can tell whether it holds.
        - Cover every situation the line reaches, not just the first one that comes to mind: each kind of input, each place it applies, the edges and the empty case.
        - Write a case the way the author would try it, from the outside.

        ## When a line is unclear

        If the line could reasonably mean two different products, don't pick one. Report a `question` for it instead: one short, specific question the author can answer by editing the instructions. Comparisons the instructions never define ("like xcode", "similar to a spreadsheet") are unclear, and so is a line whose cases would all still hold if nothing changed.

        ## Lines to specify

        \(lines.map { "- `\($0.node.lineID)` \($0.node.text)" }.joined(separator: "\n"))

        ## Report

        Your final message must be only this JSON, with one entry for every line above:

        ```json
        {
          "nodes": [
            {
              "id": "a1b2c3d4",
              "behavior": ["One or two sentences on what the product does for this line."],
              "cases": [
                "When the list is empty, the screen says there is nothing yet.",
                "Adding an item shows it at the top of the list straight away."
              ]
            },
            { "id": "e5f6a7b8", "question": "One short question the author can answer by editing the instructions." }
          ]
        }
        ```
        """
    }
}

enum BuildPrompt {
    /// `focused` is a build of particular lines rather than everything that changed. It also points at the code
    /// the map already knows about. The instructions and the map come from `AnythingMachinePrompt.shared`.
    /// Removed and rewritten lines' code was deleted by an earlier run, and this prompt never mentions it.
    /// Without `writesLauncher`, the app already wrote the launcher because it recognized the product, and the build
    /// leaves that script alone.
    static func make(project: Project, targets: [InstructionLine], focused: Bool = false, writesLauncher: Bool = true) -> String {
        let workspace = project.buildIsProjectFolder
            ? """
            Your current working directory is the project folder, and the code already in it is the product. The instruction files and the project file `\(project.fileURL.lastPathComponent)` live alongside the code. Change the code in place. Never modify, move or delete the `.am` files, the project file, or the `.anything` folder, apart from the files this prompt asks you to write.
            """
            : """
            Your current working directory is the build folder, which holds the product. Write all code there, and nowhere else. Never modify the project's `.am` instruction files.
            """

        let whatToBuild: String
        if targets.isEmpty {
            whatToBuild = "No lines changed, but the launcher at `\(project.runScriptURL.path)` is missing. Only write the launcher."
        } else {
            let list = targets.map { line -> String in
                var text = "- `\(line.node.lineID)` \(line.node.text)" + AnythingMachinePrompt.spec(line, project: project)
                // Only code built for this exact text is worth pointing at.
                if let entry = project.map.entry(for: line.node.lineID, in: line.file.relativePath),
                   entry.builtText == line.node.text, !entry.code.isEmpty {
                    text += "\n  - Its code: " + entry.code.map(\.summary).joined(separator: "; ")
                }
                if let issue = line.node.issue {
                    text += "\n  - Problem to fix: \(issue)"
                }
                return text
            }
            whatToBuild = """
            Build these lines from their text:

            \(list.joined(separator: "\n"))

            Each line comes with its spec: what the product does, and the cases that prove it. The spec was written from the instructions alone, before any code was looked at, and it is what you build. A line is done when every one of its cases holds in the product, so build all of them, and test what you can. Lines that aren't listed here are already built. Change their code only when these lines require it.
            """
        }

        // What the rest of the product offers, so a build uses those names instead of reshaping the code behind them.
        let declared = project.map.declaredInterfaces()
        let interfaces = declared.isEmpty ? "" : """
        ## What the rest of the product offers

        These names belong to lines you aren't building. Use them, and leave them as they are.

        \(declared.map { "- `\($0)`" }.joined(separator: "\n"))

        """

        let running = writesLauncher ? """
        ## Running

        Create or update the executable launcher script at `\(project.runScriptURL.path)`. It lives outside the product on purpose, so don't put a copy in the product. The author's Build and Run button runs it with your working directory as its current directory, without a terminal, and shows what it prints in a read-only log.

        The launcher must run the latest built product. The mode it uses — opening a Terminal for a command-line program, launching the .app for a Mac app, starting the server and opening the browser for a website — is determined by what the project builds. Read the full instruction tree to understand what the product is, then write a launcher that finds the most recently built output and runs it in the right mode for that kind of product.
        """ : """
        ## Running

        The app writes the launcher at `\(project.runScriptURL.path)` itself, because it recognizes what kind of product this is. Leave that script alone.
        """

        return """
        You are the build system for "\(project.name)", an Anything Machine project.

        ## Your workspace

        \(workspace)

        Everything the product saves or runs on this computer belongs inside your working directory too: data files, settings, caches, databases and virtual environments. Don't write to the user's home folder or anywhere else.

        - Choose whatever languages, frameworks and structure best satisfy the instructions, unless the instructions say otherwise.
        - The folder may already contain code from earlier builds.

        ## Only what the instructions say

        The instructions are the product's only history. Nothing exists outside them: no earlier releases, users or saved data to stay compatible with.

        - Delete code that no line needs, including cases, functions, settings and files your changes leave unused. Unused code is never harmless.
        - Other lines' code is not yours to reshape. Use what it offers, and change it only where a line you're building needs that, which you then say in your report.
        - Don't add fallbacks, compatibility code, feature flags, or handling for data from earlier versions, unless a line asks for it.
        - Don't write comments that repeat or paraphrase instruction lines. The instructions are the spec, and a comment that restates one gets mistaken for it.

        \(AnythingMachinePrompt.unbuilt(project))

        \(interfaces)
        ## What to build now

        \(whatToBuild)
        \(focused ? "\n" + AnythingMachinePrompt.startHere(targets, project: project) + "\n" : "")
        ## Unclear or conflicting lines

        If a line is too vague to implement, or it conflicts with another line, don't guess. Report an issue for it with one short, specific question the author can answer by editing the instructions.

        \(running)

        ## Done means it works

        A line is implemented only when the product really does what the line says, the way the author will use it. Don't fake behavior or work around a limitation, for example by piping in input the person is supposed to type. If something can't be done, report an issue for that line instead. Build and test what you can before you finish. A separate verification run checks each line afterwards.

        ## Report

        When you are done, write this report to `\(project.reportURL.path)`:

        ```json
        {
          "summary": "One or two sentences about what changed.",
          "nodes": [
            { "id": "a1b2c3d4", "result": "implemented", "interface": ["AppModel.load()"], "code": [{ "file": "Sources/App.swift", "symbol": "AppModel.load()", "startLine": 12, "endLine": 40 }] },
            { "id": "e5f6a7b8", "result": "issue", "issue": "Short question for the author." }
          ]
        }
        ```

        \(AnythingMachinePrompt.codeFormat)

        Include one entry for every line under "What to build now". For each implemented line, list all of its code as it is now; that replaces what the map had. You may also include other implemented lines whose code you moved or changed, with their new locations.

        `interface` is what the line's code offers the rest of the product: the few names another line would call, with nothing about how they work inside. Leave it out when a line offers nothing to anyone else.
        """
    }
}

/// Asks the agent to delete the code of removed and rewritten lines, and nothing else. It's the only run that reads
/// that code: the build run that follows starts fresh, so a rewritten line is built from its new text alone.
enum DeletePrompt {
    static func make(project: Project, removed: [RemovedLine], replaced: [RemovedLine]) -> String {
        let workspace = project.buildIsProjectFolder
            ? "Your current working directory is the project folder, and the code already in it is the product. Never modify, move or delete the `.am` files, the project file `\(project.fileURL.lastPathComponent)`, or the `.anything` folder, apart from the report this prompt asks you to write."
            : "Your current working directory is the build folder, which holds the product. Never modify the project's `.am` instruction files."
        let oldLines = removed.map { ($0, "removed from the instructions") } + replaced.map { ($0, "rewritten") }

        return """
        You are deleting old code from "\(project.name)", an Anything Machine project, before it's built again.

        ## Your workspace

        \(workspace)

        ## Code to delete

        Each entry is a line that was removed from the instructions or rewritten, with its text when it was built and the code that implemented it. Delete all of that code.

        - Only delete. Don't write new code, and don't implement or prepare anything for a rewritten line: a separate run builds it afterwards from its new text alone.
        - Some locations also hold code for lines that are still in the instructions and weren't changed. Delete only what implements the old text, and leave the rest working.
        - When deleting leaves something unused, like a helper, a case, a setting, an import or a file, delete that too. Remove calls to what you deleted, so the product still builds.
        - Leave no trace of what was there: no comments about removed code, no placeholders, no TODOs.

        \(oldLines.map { line, change in
            let code = line.entry.code.map { "  - \($0.summary)" }.joined(separator: "\n")
            return "- `\(line.lineID)` \(change), in \(line.instructionPath). It said: \(line.entry.builtText)\n" + code
        }.joined(separator: "\n"))

        ## Report

        When you are done, write this report to `\(project.reportURL.path)`:

        ```json
        {
          "summary": "One sentence about what was deleted.",
          "nodes": [
            { "id": "b2c3d4e5", "result": "deleted", "oldCode": [
              { "file": "Sources/Editor.swift", "symbol": "Editor.handleKey(_:)", "result": "trimmed" },
              { "file": "Sources/Outdent.swift", "result": "deleted" }
            ] },
            { "id": "c9d0e1f2", "result": "deleted", "oldCode": [
              { "file": "Sources/Theme.swift", "symbol": "Theme.accent", "result": "kept", "reason": "`d4e5f6a7` still uses it." }
            ] }
          ]
        }
        ```

        Include one entry for every line above. In `oldCode`, say what happened to each of its locations, with the same `file` and `symbol`: `deleted` when it's gone, `trimmed` when the location stays for other lines but the old line's part is gone, or `kept` with a `reason` naming the unchanged line that still needs it. A rewritten line whose locations you leave out isn't built, and the author sees a problem on it.
        """
    }
}

/// Two runs read the same lines without seeing each other's answer. This asks whether they described the same product.
/// Where they didn't, the line is underspecified: the instructions left the difference open, and the author decides it.
enum SpecComparePrompt {
    static func make(project: Project, readings: [(line: InstructionLine, first: LineSpec, second: ReportedSpec)]) -> String {
        let pairs = readings.map { reading in
            let firstCases = reading.first.cases.enumerated().map { "    \($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            let secondCases = (reading.second.cases ?? []).enumerated().map { "    \($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            return """
            - `\(reading.line.node.lineID)` \(reading.line.node.text)
              - First reading: \(reading.first.behavior.joined(separator: " "))
            \(firstCases)
              - Second reading: \((reading.second.behavior ?? []).joined(separator: " "))
            \(secondCases)
            """
        }.joined(separator: "\n\n")

        return """
        Two readings of the same lines of "\(project.name)", an Anything Machine project, were written separately, each from the instructions alone.

        ## Your task

        For each line, say whether the two readings describe the same product.

        - `agree` when someone using the product couldn't tell which reading was built. Different wording, ordering or detail is fine.
        - `differ` when they don't: they disagree about what happens in some situation, or one covers a case the other decides differently. Then the instructions left that open, and only the author can settle it. Write a `question` naming the difference in a form they can answer by editing the line.

        Don't pick a winner, and don't invent a third reading.

        ## The readings

        \(pairs)

        ## Report

        Your final message must be only this JSON, with one entry for every line above:

        ```json
        {
          "nodes": [
            { "id": "a1b2c3d4", "result": "agree" },
            { "id": "e5f6a7b8", "result": "differ", "question": "Does pressing return at the end of a line add the new line above or below it?" }
          ]
        }
        ```
        """
    }
}

/// Asks for the build report again, when the one a build left behind isn't in a shape the app can read. The work is
/// already in the product; without a report the app would mark every line unbuilt and build it all a second time.
enum ReportPrompt {
    static func make(project: Project, targets: [InstructionLine], found: String?) -> String {
        let wrote = found.map { """
        This is what the build wrote, which the app couldn't read:

        ```json
        \($0.prefix(4000))
        ```

        Keep the lines and code locations it names, correcting them against the product where they're wrong.
        """ } ?? "The build left no report at all, so work out what it did from the product."

        return """
        A build of "\(project.name)", an Anything Machine project, has just finished, but its report isn't in a shape the app can read. Write that report again. Don't change any code.

        \(wrote)

        ## The lines it was building

        \(targets.map { "- `\($0.node.lineID)` \($0.node.text)" }.joined(separator: "\n"))

        For each line, say whether the product now does what it says. Use the map to find code, and read only what you need.

        ## Report

        Write this to `\(project.reportURL.path)`, and nothing else. The shape matters: a top-level `nodes` array, each entry with `id` and `result`, and line numbers as `startLine` and `endLine`.

        ```json
        {
          "summary": "One or two sentences about what changed.",
          "nodes": [
            { "id": "a1b2c3d4", "result": "implemented", "code": [{ "file": "Sources/App.swift", "symbol": "AppModel.load()", "startLine": 12, "endLine": 40 }] },
            { "id": "e5f6a7b8", "result": "issue", "issue": "Short question for the author." }
          ]
        }
        ```

        \(AnythingMachinePrompt.codeFormat)

        Include one entry for every line above.
        """
    }
}

/// Asks the agent to review lines for problems before anything is built. It writes nothing.
enum CheckPrompt {
    static func make(project: Project, targets: [InstructionLine]) -> String {
        """
        You are checking the instructions of "\(project.name)", an Anything Machine project, before anything is built.

        ## Your task

        Review the lines under "Lines to check", with the rest of the instructions as context, the way a compiler checks source code before building it. Don't create, change or delete any file. You may read the product in `\(project.buildURL.path)` to understand what already exists.

        Report an issue for a line when it:
        - is too vague to build without guessing
        - contradicts another line
        - relies on something the instructions never describe
        - can't be built as written

        Lines that are clear enough to build are `ok`. Don't report style preferences. Most lines can be checked from the instructions alone, so only read the product when a line depends on it.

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

        let bugLines = lines.filter { $0.node.isBug }
        let bugNote = bugLines.isEmpty ? "" : "\nA line with a reported bug passes only when that specific behavior is gone — check that the reported behavior is no longer present, not just that the line works in general.\n"

        return """
        You are verifying "\(project.name)", an Anything Machine project: proving whether the product really does what its instructions say.

        ## Your workspace

        Your current working directory is the build folder, which holds the product. Don't create, change or delete any product file. Put any scratch files you need in `\(project.verifyScratchURL.path)`. If it exists, the launcher at `\(project.runScriptURL.path)` starts the product.

        ## Lines to verify

        \(evidence)

        Each line comes with the cases from its spec. Check every case, and report `failed` when any of them doesn't hold or you can't check it. A line passes only when all of its cases do. Comments, names and log messages in the code aren't evidence: a comment saying the code does what the line says proves nothing.

        Say what you saw for each case, in `observations`, in the same order as the cases, one short sentence each. Where a case carries what the last check saw, compare it with what the product does now. When they differ, put what changed in `changed`, even if the case still passes. That is how the author finds out that something moved when nothing asked it to.\(bugNote)
        \(lines.map { AnythingMachinePrompt.describe($0, project: project) + AnythingMachinePrompt.spec($0, project: project, lastSeen: true) }.joined(separator: "\n"))

        ## Report

        Write this report to `\(project.verifyReportURL.path)`:

        ```json
        {
          "nodes": [
            { "id": "a1b2c3d4", "result": "passed", "evidence": "One sentence on what you saw, naming the cases you checked by number.", "observations": ["What case 1 did.", "What case 2 did."], "changed": "Optional: what the product does differently from the last check.", "code": [{ "file": "Sources/App.swift", "symbol": "AppModel.load()" }] },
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

        Read source files whole, not just their first lines, so the instructions cover everything they do. When you need several files, read them all in one step instead of one per step.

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

/// Asks the agent to break a node into child sub-processes and return them as JSON.
enum ExpandPrompt {
    static func make(project: Project, target: InstructionLine) -> String {
        """
        You are expanding a line in "\(project.name)", an Anything Machine project.

        ## Your task

        Break the target line into at most 5 concrete child lines that together refine and implement it. Each child should be a self-contained step, behavior, or detail — specific enough to build or verify on its own.

        Target line: `\(target.node.lineID)` \(target.node.text)

        ## Rules

        - Write 2 to 5 children. Fewer is better when the idea is simple.
        - Keep each child under \(AMNode.maxLength) characters.
        - Children should be parallel and non-overlapping.
        - Write in plain English, as instructions or definitions, in the same style as the rest of the file.
        - Don't repeat the parent's text in the children. Each child refines and adds detail to it.

        ## Report

        Your final message must be only this JSON:

        ```json
        {
          "children": [
            "First child line",
            "Second child line"
          ]
        }
        ```
        """
    }
}
