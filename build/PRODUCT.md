# Anything Machine

## One line

Xcode for natural language. You write a project as files of plain-English instructions, and the Anything Machine builds them into working software. You never see or touch the generated code, the same way you never look at the binary Swift builds.

## The idea

Programming languages became a layer over machine code. This makes instructions to AI a layer over programming languages. The instructions are the source. The code in whatever language AI can read and write (Swift, TypeScript, Python, anything) is a build product, like a binary.

## What it keeps from the original Anything Machine

- **Node.** One line holding a definition or an instruction. Lines stay short, so big ideas get split into smaller ones.
- **Children.** Lines indented under a node refine it. A child inherits the context of every line above it.
- **Branch.** An alternate version of a node. One branch is primary, and that is the one that builds.
- **Status.** Each node is *unimplemented*, *in progress* or *implemented*. Editing a node sets it back to unimplemented, which marks it for rebuild.

## How it works

- **Project.** A `.amproj` project file, like an `.xcodeproj`. It references the folder that holds the instruction files, which by default is the folder the project file sits in. You open the project file, not a folder.
- **File.** A `.am` file: a tree of plain-English lines indented with tabs. Only primary branches are written in it.
- **Project state.** The project file also holds each line's status, issues, built files, inactive branches and the chosen agent. Each build's prompt, raw agent output and report go in `.anything/logs/`.
- **Build folder.** Everything the agent builds goes in a visible `build/` folder in the project, including anything the product saves or runs locally. Deleting it forces a clean build. The agent's launcher (`run.sh`) and build report live in `.anything/`, outside the product.
- **Import.** In an open project, Import Folder picks the folder that holds an existing product. That folder becomes the project's build folder, and the current instructions move to the Trash. An agent then reads the folder, including subfolders, and writes `.am` files in the project folder describing it. The product's files stay where they are, and every imported line starts as implemented.
- **Navigator.** Shows every file in the project folder, including build output, and updates live. Instruction files open in the tree editor, and everything else opens in a Quick Look preview inside the app.
- **Build.** An AI coding agent turns unimplemented nodes into code, using the lines above as context and the lines below as the spec. The code goes into the build folder.
- **Agents.** The AI work is done by local coding agents, Claude Code or Codex, running on the user's machine with the user's own login. The app does not call an AI API directly. The agent writes the code, runs it and reports back.
- **Incremental.** Only changed nodes, and whatever depends on them, rebuild.
- **Trace.** Every generated file maps back to the lines that produced it, so problems show up on the instruction line, not in the code.
- **Errors.** When a line is unclear or contradicts another line, the build stops on that line and asks a question, like a compiler error.
- **Build and Run.** The play button builds whatever changed, then runs the product if the build succeeded. Build on its own is in the Product menu.

## Version 1

A native macOS SwiftUI app (this project) with:

1. A project navigator for opening a local project folder and its instruction files.
2. A tree editor with indent and outdent, collapse, branches and status dots.
3. Agent setup: find Claude Code and Codex on the machine, check that each is signed in, and pick which one builds the project.
4. Build, which gives unimplemented nodes to the chosen agent, lets it write code to the build folder and updates node status from its results.
5. Run and a live log of agent, build and run output.
6. Build errors shown on the instruction lines that caused them.

Everything is local. It has no connection to Full Circle or the web version.

## Principles

- Plain English. The AI works out what each line means and what it refers to.
- The instructions are the only source of truth. Generated code is disposable and can always be rebuilt.
- The language does not depend on any one programming language.
