import AppKit
import SwiftUI

struct EditorLine {
    let node: AMNode
    let depth: Int
}

func visibleEditorLines(under root: AMNode) -> [EditorLine] {
    var result: [EditorLine] = []
    func walk(_ node: AMNode, depth: Int) {
        result.append(EditorLine(node: node, depth: depth))
        guard node.isExpanded else { return }
        for child in node.children { walk(child, depth: depth + 1) }
    }
    for child in root.children { walk(child, depth: 0) }
    return result
}

/// Where each model line starts in the text on screen, past its indentation. The text can hold blank lines the model
/// doesn't keep, so counting the model's own line lengths drifts as soon as the author leaves a gap.
func modelLineStarts(in text: NSString, count: Int) -> [Int] {
    var starts: [Int] = []
    var pos = 0
    while starts.count < count, pos < text.length || (pos == 0 && text.length == 0) {
        let lineRange = text.lineRange(for: NSRange(location: pos, length: 0))
        var start = lineRange.location
        while start < text.length, text.character(at: start) == 9 { start += 1 }
        let content = text.substring(with: NSRange(location: start, length: max(NSMaxRange(lineRange) - start, 0)))
        if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            starts.append(start)
        }
        guard lineRange.length > 0 else { break }
        pos = NSMaxRange(lineRange)
    }
    return starts
}

func toPlainText(_ lines: [EditorLine]) -> String {
    lines.map { String(repeating: "\t", count: $0.depth) + $0.node.text }.joined(separator: "\n")
}

private let levelColors: [NSColor] = [.systemBlue, .systemPurple, .systemTeal, .systemOrange, .systemPink, .systemGreen]
private let gutterBandWidth: CGFloat = 12
private let indentWidth: CGFloat = 24
private let dotSize: CGFloat = 8
private let verifiedDotSize: CGFloat = 11
private let dotRightPad: CGFloat = 8

// MARK: - Gutter

final class AMGutterView: NSRulerView {
    var lines: [EditorLine] = []
    /// Where each of those lines starts in the text on screen.
    var starts: [Int] = []
    var onToggle: ((AMNode) -> Void)?

    override var isFlipped: Bool { true }

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        ruleThickness = gutterBandWidth
    }

    required init(coder: NSCoder) { fatalError() }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? NSTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer
        else { return }

        // The ruler doesn't scroll with the text, so a line's place in the document is turned into a place here.
        let visibleRect = scrollView?.contentView.bounds ?? bounds
        let text = tv.string as NSString

        for (index, line) in lines.enumerated() {
            guard let lineStart = starts[safe: index] else { break }
            let length = max(min(line.node.text.utf16.count, text.length - lineStart), 1)
            let lineGlyphRange = lm.glyphRange(forCharacterRange: NSRange(location: lineStart, length: length), actualCharacterRange: nil)
            let lineRect = lm.boundingRect(forGlyphRange: lineGlyphRange, in: tc)
            let y = lineRect.minY + tv.textContainerInset.height - visibleRect.minY
            guard y + lineRect.height >= rect.minY else { continue }
            guard y <= rect.maxY else { break }

            let bandRect = NSRect(x: 0, y: y, width: gutterBandWidth, height: lineRect.height)
            let color = levelColors[line.depth % levelColors.count]
            let alpha: CGFloat = line.node.children.isEmpty ? 0.15 : 0.55
            color.withAlphaComponent(alpha).setFill()
            NSBezierPath(rect: bandRect).fill()

            if !line.node.children.isEmpty {
                let chevron = line.node.isExpanded ? "chevron.down" : "chevron.right"
                let config = NSImage.SymbolConfiguration(pointSize: 7, weight: .bold)
                    .applying(.init(paletteColors: [.white.withAlphaComponent(0.9)]))
                if let img = NSImage(systemSymbolName: chevron, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config) {
                    let imgSize = img.size
                    let imgRect = NSRect(
                        x: (gutterBandWidth - imgSize.width) / 2,
                        y: bandRect.midY - imgSize.height / 2,
                        width: imgSize.width, height: imgSize.height
                    )
                    img.draw(in: imgRect)
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let tv = clientView as? NSTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer
        else { return }

        let visibleRect = scrollView?.contentView.bounds ?? bounds
        let adjustedY = point.y + visibleRect.minY - tv.textContainerInset.height

        let text = tv.string as NSString
        for (index, line) in lines.enumerated() {
            guard !line.node.children.isEmpty else { continue }
            guard let lineStart = starts[safe: index] else { break }
            let lineGlyphRange = lm.glyphRange(forCharacterRange: NSRange(location: lineStart, length: max(line.node.text.utf16.count, 1)), actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: lineGlyphRange, in: tc)
            if adjustedY >= rect.minY && adjustedY < rect.maxY {
                onToggle?(line.node)
                return
            }
        }
    }
}

// MARK: - Dots overlay

final class AMDotsView: NSView {
    var lines: [EditorLine] = []
    /// Where each of those lines starts in the text on screen.
    var starts: [Int] = []
    weak var host: NSScrollView?
    private var ownedTrackingAreas: [NSTrackingArea] = []

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let tv = host?.documentView as? NSTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer
        else { return }

        let visibleRect = host?.contentView.bounds ?? bounds
        let text = tv.string as NSString

        for (index, line) in lines.enumerated() {
            guard let lineStart = starts[safe: index] else { break }
            let lineGlyphRange = lm.glyphRange(forCharacterRange: NSRange(location: lineStart, length: max(line.node.text.utf16.count, 1)), actualCharacterRange: nil)
            let lineRect = lm.boundingRect(forGlyphRange: lineGlyphRange, in: tc)
            let y = lineRect.minY + tv.textContainerInset.height - visibleRect.minY

            let node = line.node
            let hasIssue = node.issue != nil
            let verified = node.status == .implemented && !hasIssue && node.verification?.result == .passed

            if verified {
                let sz = verifiedDotSize
                let dotRect = NSRect(x: bounds.width - sz - dotRightPad,
                                     y: y + (lineRect.height - sz) / 2,
                                     width: sz, height: sz)
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
                let config = NSImage.SymbolConfiguration(pointSize: 6, weight: .heavy)
                if let img = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                    .withSymbolConfiguration(config) {
                    let iw = img.size.width, ih = img.size.height
                    img.draw(in: NSRect(x: dotRect.midX - iw / 2, y: dotRect.midY - ih / 2, width: iw, height: ih))
                }
            } else {
                let color: NSColor = hasIssue ? .systemRed :
                    node.status == .implemented ? .systemGreen :
                    node.status == .inProgress ? .systemOrange :
                    NSColor.systemGray.withAlphaComponent(0.6)
                let sz = dotSize
                let dotRect = NSRect(x: bounds.width - sz - dotRightPad,
                                     y: y + (lineRect.height - sz) / 2,
                                     width: sz, height: sz)
                color.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }
        }
    }

    func rebuildTrackingAreas() {
        for area in ownedTrackingAreas { removeTrackingArea(area) }
        ownedTrackingAreas.removeAll()

        guard let tv = host?.documentView as? NSTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer
        else { return }

        let visibleRect = host?.contentView.bounds ?? bounds
        let text = tv.string as NSString

        for (index, line) in lines.enumerated() {
            guard let lineStart = starts[safe: index] else { break }
            let lineGlyphRange = lm.glyphRange(forCharacterRange: NSRange(location: lineStart, length: max(line.node.text.utf16.count, 1)), actualCharacterRange: nil)
            let lineRect = lm.boundingRect(forGlyphRange: lineGlyphRange, in: tc)
            let y = lineRect.minY + tv.textContainerInset.height - visibleRect.minY
            let area = NSTrackingArea(
                rect: NSRect(x: 0, y: y, width: bounds.width, height: lineRect.height),
                options: [.mouseEnteredAndExited, .activeInActiveApp],
                owner: self,
                userInfo: ["index": index]
            )
            addTrackingArea(area)
            ownedTrackingAreas.append(area)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard let index = event.trackingArea?.userInfo?["index"] as? Int,
              lines.indices.contains(index)
        else { return }
        let node = lines[index].node
        var tip = node.issue != nil ? (node.isBug ? "Bug" : "Issue") + ": \(node.issue!)" : node.status.label
        if let v = node.verification {
            let label = v.result == .passed ? "Verified" : "Verification failed"
            tip += "\n\(label), \(v.date.formatted(date: .abbreviated, time: .shortened))"
            if !v.evidence.isEmpty { tip += "\n\(v.evidence)" }
        } else if node.status == .implemented {
            tip += "\nNot verified yet"
        }
        toolTip = tip
    }

    override func mouseExited(with event: NSEvent) {
        toolTip = nil
    }
}

// MARK: - Text view

final class AMEditorTextView: NSTextView {
    weak var coordinator: PlainTextEditorView.Coordinator?

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        coordinator?.flagsChanged(in: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        coordinator?.drawGhost(in: self)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        coordinator?.updateCommandLink(in: self)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        coordinator?.clearCommandLink(in: self)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           let coord = coordinator,
           coord.handleCommandClick(at: event.locationInWindow, in: self) {
            return
        }
        super.mouseDown(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let link = coordinator?.commandLink,
              let lm = layoutManager,
              let tc = textContainer
        else { return }
        let glyphRange = lm.glyphRange(forCharacterRange: link.range, actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        addCursorRect(rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y), cursor: .pointingHand)
    }
}

// MARK: - NSViewRepresentable

struct PlainTextEditorView: NSViewRepresentable {
    let file: InstructionFile
    let project: Project
    let visibleRoot: AMNode

    func makeCoordinator() -> Coordinator {
        Coordinator(file: file, project: project, visibleRoot: visibleRoot)
    }

    func makeNSView(context: Context) -> NSView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView

        let tv = AMEditorTextView(frame: textView.frame, textContainer: textView.textContainer)
        tv.coordinator = context.coordinator
        context.coordinator.textView = tv
        scrollView.documentView = tv

        tv.isRichText = false
        tv.isEditable = true
        tv.isSelectable = true
        tv.allowsUndo = false
        tv.font = .systemFont(ofSize: NSFont.systemFontSize + 1)
        tv.textContainerInset = NSSize(width: 6, height: 4)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        // Without room to grow, the view stops at its first size and the text below it can't be reached.
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.containerSize = NSSize(width: tv.frame.width, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.heightTracksTextView = false
        tv.delegate = context.coordinator

        // Gutter
        let gutter = AMGutterView(scrollView: scrollView, orientation: .verticalRuler)
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        gutter.clientView = tv
        gutter.onToggle = { [weak p = project, weak f = file] node in
            guard let p, let f else { return }
            p.perform(.toggleExpanded, on: node, in: f)
        }

        // Dots overlay
        let dots = AMDotsView()
        dots.host = scrollView
        context.coordinator.dotsView = dots

        let container = NSView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        dots.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)
        container.addSubview(dots)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            dots.topAnchor.constraint(equalTo: container.topAnchor),
            dots.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            dots.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            dots.widthAnchor.constraint(equalToConstant: dotSize + dotRightPad * 2),
        ])

        // Redraw dots when scroll position changes
        NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak dots, weak gutter] _ in
            dots?.needsDisplay = true
            dots?.rebuildTrackingAreas()
            gutter?.needsDisplay = true
        }

        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(file: file, project: project, visibleRoot: visibleRoot)
    }
}

// MARK: - Coordinator

extension PlainTextEditorView {
    final class Coordinator: NSObject, NSTextViewDelegate {
        var file: InstructionFile
        var project: Project
        var visibleRoot: AMNode
        weak var textView: AMEditorTextView?
        weak var dotsView: AMDotsView?

        var isUpdating = false
        var lastFocusSerial = -1

        // Burst typing undo: snapshot taken just before the first keystroke of a burst
        var preBurstSnapshot: FileSnapshot? = nil
        var burstUndoRegistered = false

        // Ghost text (autocomplete): a suggested completion drawn in gray after the caret.
        // It is never part of the text storage, so the model, undo and selection never see it.
        struct Ghost {
            let location: Int
            let text: String
        }
        var ghost: Ghost? = nil

        // Command-hover link (Xcode-style): text matching another node's text, found under the mouse while
        // Command is held. Nothing is marked up otherwise.
        struct NodeLink {
            let range: NSRange
            let node: AMNode
            let file: InstructionFile
        }
        var commandLink: NodeLink? = nil

        init(file: InstructionFile, project: Project, visibleRoot: AMNode) {
            self.file = file
            self.project = project
            self.visibleRoot = visibleRoot
        }

        // MARK: - Update from SwiftUI

        func update(file: InstructionFile, project: Project, visibleRoot: AMNode) {
            self.file = file
            self.project = project
            self.visibleRoot = visibleRoot

            guard let tv = textView else { return }

            let modelText = toPlainText(visibleEditorLines(under: visibleRoot))
            // Blank lines are spacing the author typed, and the model doesn't keep them. They're no reason to rewrite
            // what's on screen: doing that would put back every line they were in the middle of deleting.
            func withoutBlanks(_ text: String) -> String {
                text.components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .joined(separator: "\n")
            }

            if !isUpdating && withoutBlanks(tv.string) != withoutBlanks(modelText) {
                isUpdating = true
                ghost = nil
                commandLink = nil
                let sel = tv.selectedRange()
                tv.textStorage?.beginEditing()
                tv.textStorage?.replaceCharacters(
                    in: NSRange(location: 0, length: tv.textStorage?.length ?? 0),
                    with: modelText
                )
                tv.textStorage?.setAttributes(
                    [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize + 1)],
                    range: NSRange(location: 0, length: tv.textStorage?.length ?? 0)
                )
                tv.textStorage?.endEditing()
                let clamped = min(sel.location, tv.string.utf16.count)
                tv.setSelectedRange(NSRange(location: clamped, length: 0))
                isUpdating = false
            }

            let lines = visibleEditorLines(under: visibleRoot)
            applyAttributedStyles(in: tv)
            updateGutterAndDots(lines: lines, in: tv)

            if let req = project.editor.focusRequest, req.serial != lastFocusSerial {
                lastFocusSerial = req.serial
                handleFocusRequest(req, lines: lines, in: tv)
            }
        }

        private func updateGutterAndDots(lines: [EditorLine], in tv: NSTextView) {
            guard let scrollView = tv.enclosingScrollView else { return }
            let starts = modelLineStarts(in: tv.string as NSString, count: lines.count)
            if let gutter = scrollView.verticalRulerView as? AMGutterView {
                gutter.lines = lines
                gutter.starts = starts
                gutter.needsDisplay = true
            }
            if let dots = dotsView {
                dots.lines = lines
                dots.starts = starts
                dots.needsDisplay = true
                dots.rebuildTrackingAreas()
            }
        }

        private func handleFocusRequest(_ req: FocusRequest, lines: [EditorLine], in tv: NSTextView) {
            guard let idx = lines.firstIndex(where: { $0.node.id == req.nodeID }) else { return }
            let text = tv.string as NSString
            guard let charPos = modelLineStarts(in: text, count: lines.count)[safe: idx] else { return }
            let lineLen = lines[idx].node.text.utf16.count
            let location: Int
            switch req.caret {
            case .start: location = charPos
            case .end: location = charPos + lineLen
            case .offset(let o): location = charPos + min(o, lineLen)
            }
            let clamped = min(location, text.length)
            tv.window?.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: clamped, length: 0))
            tv.scrollRangeToVisible(NSRange(location: clamped, length: 0))
        }

        // MARK: - Attributed styles (duplicate lines, command-hover link)

        func applyAttributedStyles(in tv: NSTextView) {
            guard let storage = tv.textStorage else { return }
            let fullRange = NSRange(location: 0, length: storage.length)
            guard fullRange.length > 0 else { return }

            storage.beginEditing()
            storage.removeAttribute(.foregroundColor, range: fullRange)
            storage.removeAttribute(.underlineStyle, range: fullRange)
            storage.removeAttribute(.underlineColor, range: fullRange)

            // Duplicate lines are errors: they block builds, and links to their text are ambiguous
            let duplicates = Set(project.duplicateLines.map { ObjectIdentifier($0.node) })
            if !duplicates.isEmpty {
                let lines = visibleEditorLines(under: visibleRoot)
                let starts = modelLineStarts(in: tv.string as NSString, count: lines.count)
                for (line, start) in zip(lines, starts) where duplicates.contains(ObjectIdentifier(line.node)) {
                    let range = NSRange(location: start, length: line.node.text.utf16.count)
                    guard NSMaxRange(range) <= storage.length else { continue }
                    storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.union(.patternDot).rawValue, range: range)
                    storage.addAttribute(.underlineColor, value: NSColor.systemRed, range: range)
                }
            }

            if let link = commandLink, NSMaxRange(link.range) <= storage.length {
                storage.addAttribute(.foregroundColor, value: NSColor.linkColor, range: link.range)
                storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: link.range)
            }
            storage.endEditing()
            tv.window?.invalidateCursorRects(for: tv)
        }

        // MARK: - NSTextViewDelegate: text changes

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString string: String?) -> Bool {
            // Snapshot before first keystroke of a new burst (for undo)
            let focusedLineID = project.editor.focusedNodeID.flatMap { file.node(withID: $0)?.lineID }
            let isContinuation: Bool
            if let last = project.editor.lastTextEdit,
               last.lineID == (focusedLineID ?? ""),
               Date().timeIntervalSince(last.date) < 1.0 {
                isContinuation = true
            } else {
                isContinuation = false
            }
            if !isContinuation {
                let focLine = project.editor.focusedNodeID.flatMap { file.node(withID: $0)?.lineID }
                preBurstSnapshot = file.undoSnapshot(focusedLineID: focLine, includesStatus: false)
                burstUndoRegistered = false
            }

            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, !isUpdating else { return }
            commandLink = nil

            // Register undo once per burst, using the pre-burst snapshot
            if !burstUndoRegistered, let snapshot = preBurstSnapshot {
                project.registerUndo(restoring: snapshot, in: file, actionName: "Typing")
                burstUndoRegistered = true
            }

            let focusedLineID = project.editor.focusedNodeID.flatMap { file.node(withID: $0)?.lineID }
            project.editor.lastTextEdit = (lineID: focusedLineID ?? "", date: Date())

            isUpdating = true
            file.applyEditorText(tv.string, visibleRoot: visibleRoot)
            isUpdating = false

            let lines = visibleEditorLines(under: visibleRoot)
            applyAttributedStyles(in: tv)
            updateGutterAndDots(lines: lines, in: tv)
            project.didEdit()
            tryShowInlineCompletion(in: tv)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, !isUpdating else { return }
            clearGhost(in: tv)
            updateFocusFromCursor(in: tv)
        }

        private func updateFocusFromCursor(in tv: NSTextView) {
            let cursorPos = tv.selectedRange().location
            let lines = visibleEditorLines(under: visibleRoot)
            var pos = 0
            for line in lines {
                let lineLen = line.depth + line.node.text.utf16.count
                if cursorPos <= pos + lineLen {
                    if project.editor.focusedNodeID != line.node.id {
                        flushBurst()
                        project.editor.focusedNodeID = line.node.id
                    }
                    return
                }
                pos += lineLen + 1
            }
            if let last = lines.last, project.editor.focusedNodeID != last.node.id {
                flushBurst()
                project.editor.focusedNodeID = last.node.id
            }
        }

        func flushBurst() {
            preBurstSnapshot = nil
            burstUndoRegistered = false
            project.editor.lastTextEdit = nil
        }

        // MARK: - NSTextViewDelegate: commands (Return, Tab)

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSStandardKeyBindingResponding.insertNewline(_:)) {
                return handleReturn(in: textView)
            }
            if commandSelector == #selector(NSStandardKeyBindingResponding.insertTab(_:)) {
                return handleTab(in: textView)
            }
            return false
        }

        private func handleReturn(in tv: NSTextView) -> Bool {
            let sel = tv.selectedRange()
            let text = tv.string as NSString

            // Count leading tabs of the current line
            var lineStart = sel.location
            while lineStart > 0 && text.character(at: lineStart - 1) != UInt16(("\n" as UnicodeScalar).value) {
                lineStart -= 1
            }
            var tabCount = 0
            var pos = lineStart
            while pos < text.length && text.character(at: pos) == UInt16(("\t" as UnicodeScalar).value) {
                tabCount += 1
                pos += 1
            }

            tv.insertText("\n" + String(repeating: "\t", count: tabCount), replacementRange: sel)
            return true
        }

        private func handleTab(in tv: NSTextView) -> Bool {
            if ghost != nil {
                acceptGhost(in: tv)
                return true
            }
            tv.insertText("\t", replacementRange: tv.selectedRange())
            return true
        }

        // MARK: - Ghost text (inline autocomplete)

        func tryShowInlineCompletion(in tv: NSTextView) {
            clearGhost(in: tv)
            let sel = tv.selectedRange()
            guard sel.length == 0, sel.location > 0 else { return }

            let text = tv.string as NSString
            let newline = UInt16(("\n" as UnicodeScalar).value)
            let space = UInt16((" " as UnicodeScalar).value)

            // Only complete when the caret is at the end of a line or followed by a space
            let next: UInt16? = sel.location < text.length ? text.character(at: sel.location) : nil
            if let next, next != newline && next != space { return }

            // Get typed content of current line up to cursor
            var lineStart = sel.location
            while lineStart > 0 && text.character(at: lineStart - 1) != newline {
                lineStart -= 1
            }
            var contentStart = lineStart
            while contentStart < sel.location && text.character(at: contentStart) == UInt16(("\t" as UnicodeScalar).value) {
                contentStart += 1
            }
            let typed = text.substring(with: NSRange(location: contentStart, length: sel.location - contentStart))
            guard !typed.isEmpty else { return }

            // Find a node whose text starts with what's typed (case-insensitive)
            let lowerTyped = typed.lowercased()
            var candidate: String? = nil
            for f in project.files {
                for node in f.activeNodes {
                    let lower = node.text.lowercased()
                    if lower.hasPrefix(lowerTyped) && node.text.count > typed.count {
                        candidate = node.text
                        break
                    }
                }
                if candidate != nil { break }
            }

            guard let full = candidate, let storage = tv.textStorage else { return }
            let completion = String(full.dropFirst(typed.count))
            guard !completion.isEmpty else { return }

            // Widen the space after the caret so the drawn suggestion doesn't overlap the rest of the line
            if next == space {
                let width = (completion as NSString).size(withAttributes: [.font: ghostFont(in: tv, at: sel.location)]).width
                storage.addAttribute(.kern, value: width, range: NSRange(location: sel.location, length: 1))
            }
            ghost = Ghost(location: sel.location, text: completion)
            tv.needsDisplay = true
        }

        func clearGhost(in tv: NSTextView) {
            guard ghost != nil else { return }
            ghost = nil
            if let storage = tv.textStorage, storage.length > 0 {
                storage.removeAttribute(.kern, range: NSRange(location: 0, length: storage.length))
            }
            tv.needsDisplay = true
        }

        func acceptGhost(in tv: NSTextView) {
            guard let accepted = ghost else { return }
            clearGhost(in: tv)
            // Typed in for real, so the normal change pipeline fires
            tv.insertText(accepted.text, replacementRange: NSRange(location: accepted.location, length: 0))
        }

        func drawGhost(in tv: NSTextView) {
            guard let ghost,
                  let lm = tv.layoutManager,
                  let tc = tv.textContainer,
                  ghost.location > 0,
                  ghost.location <= tv.string.utf16.count
            else { return }
            // Draw right after the character before the caret, on its line
            let prevGlyph = lm.glyphIndexForCharacter(at: ghost.location - 1)
            let lineRect = lm.lineFragmentRect(forGlyphAt: prevGlyph, effectiveRange: nil)
            let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: prevGlyph, length: 1), in: tc)
            let origin = tv.textContainerOrigin
            (ghost.text as NSString).draw(
                at: NSPoint(x: glyphRect.maxX + origin.x, y: lineRect.minY + origin.y),
                withAttributes: [
                    .font: ghostFont(in: tv, at: ghost.location),
                    .foregroundColor: NSColor.tertiaryLabelColor
                ]
            )
        }

        private func ghostFont(in tv: NSTextView, at location: Int) -> NSFont {
            let fallback = tv.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize + 1)
            guard location > 0, let storage = tv.textStorage, location - 1 < storage.length else { return fallback }
            return storage.attribute(.font, at: location - 1, effectiveRange: nil) as? NSFont ?? fallback
        }

        // MARK: - Command+hover link (Xcode-style)

        func flagsChanged(in tv: AMEditorTextView) {
            updateCommandLink(in: tv)
        }

        func updateCommandLink(in tv: AMEditorTextView) {
            guard NSEvent.modifierFlags.contains(.command),
                  let mouse = tv.window?.mouseLocationOutsideOfEventStream,
                  let charIndex = characterIndex(at: mouse, in: tv),
                  let link = nodeLink(at: charIndex, in: tv)
            else {
                clearCommandLink(in: tv)
                return
            }
            if commandLink?.range != link.range || commandLink?.node !== link.node {
                commandLink = link
                applyAttributedStyles(in: tv)
            }
        }

        /// The longest text around a character that matches another node's text, case-insensitively and on word
        /// boundaries. A line never links to its own node.
        private func nodeLink(at charIndex: Int, in tv: NSTextView) -> NodeLink? {
            let text = tv.string as NSString
            let lineRange = text.lineRange(for: NSRange(location: charIndex, length: 0))
            var contentStart = lineRange.location
            while contentStart < NSMaxRange(lineRange), text.character(at: contentStart) == 9 { contentStart += 1 }
            var contentEnd = NSMaxRange(lineRange)
            while contentEnd > contentStart, text.character(at: contentEnd - 1) == 10 { contentEnd -= 1 }
            let content = NSRange(location: contentStart, length: contentEnd - contentStart)
            guard content.length > 0, NSLocationInRange(charIndex, content) else { return nil }

            let lines = visibleEditorLines(under: visibleRoot)
            let starts = modelLineStarts(in: text, count: lines.count)
            let ownNode = starts.firstIndex(of: contentStart).map { lines[$0].node }

            func isWordCharacter(at index: Int) -> Bool {
                guard let scalar = UnicodeScalar(text.character(at: index)) else { return false }
                return CharacterSet.alphanumerics.contains(scalar)
            }

            var best: NodeLink? = nil
            for pFile in project.files {
                for node in pFile.activeNodes where node !== ownNode {
                    let target = node.text.trimmingCharacters(in: .whitespaces)
                    guard !target.isEmpty, target.utf16.count > (best?.range.length ?? 0) else { continue }
                    var searchRange = content
                    while searchRange.length > 0 {
                        let found = text.range(of: target, options: .caseInsensitive, range: searchRange)
                        guard found.location != NSNotFound else { break }
                        let bounded = (found.location == content.location || !isWordCharacter(at: found.location - 1))
                            && (NSMaxRange(found) == NSMaxRange(content) || !isWordCharacter(at: NSMaxRange(found)))
                        if bounded, NSLocationInRange(charIndex, found) {
                            best = NodeLink(range: found, node: node, file: pFile)
                            break
                        }
                        searchRange = NSRange(location: found.location + 1, length: NSMaxRange(content) - found.location - 1)
                    }
                }
            }
            return best
        }

        /// The character under a point in window coordinates, or nil when the point isn't over any text.
        private func characterIndex(at locationInWindow: CGPoint, in tv: NSTextView) -> Int? {
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return nil }
            let viewPoint = tv.convert(locationInWindow, from: nil)
            let origin = tv.textContainerOrigin
            let containerPoint = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
            let glyphIndex = lm.glyphIndex(for: containerPoint, in: tc)
            // glyphIndex(for:) returns the nearest glyph; only count it when the point is actually over it
            let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
            guard glyphRect.contains(containerPoint) else { return nil }
            let charIndex = lm.characterIndexForGlyph(at: glyphIndex)
            return charIndex < tv.string.utf16.count ? charIndex : nil
        }

        func clearCommandLink(in tv: NSTextView) {
            if commandLink != nil {
                commandLink = nil
                applyAttributedStyles(in: tv)
            }
        }

        // Returns true when a command-click navigation was handled
        @discardableResult
        func handleCommandClick(at locationInWindow: CGPoint, in tv: AMEditorTextView) -> Bool {
            guard let charIndex = characterIndex(at: locationInWindow, in: tv),
                  let link = nodeLink(at: charIndex, in: tv)
            else { return false }

            clearCommandLink(in: tv)

            let targetNode = link.node
            let targetFile = link.file

            // Ensure the target node's ancestors are expanded so it's visible
            var ancestor = targetNode.parent
            while let p = ancestor, !p.isRoot {
                p.isExpanded = true
                ancestor = p.parent
            }

            project.editor.rootNodeID = nil

            if targetFile === file {
                project.editor.focus(targetNode)
            } else {
                project.selectedURL = targetFile.url
                project.editor.focus(targetNode)
            }

            return true
        }
    }
}
