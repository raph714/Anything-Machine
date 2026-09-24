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

        let visibleRect = scrollView?.contentView.bounds ?? bounds
        let glyphRange = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
        let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let text = tv.string as NSString

        for (index, line) in lines.enumerated() {
            let lineStart = lineCharStart(for: index, in: text)
            guard lineStart <= NSMaxRange(charRange) else { break }
            guard charRange.contains(lineStart) || lineStart == charRange.location else {
                if lineStart > NSMaxRange(charRange) { break }
                continue
            }

            let lineGlyphRange = lm.glyphRange(forCharacterRange: NSRange(location: lineStart, length: max(line.node.text.utf16.count, 1)), actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: lineGlyphRange, in: tc)
            let bandRect = NSRect(x: 0, y: rect.minY + tv.textContainerInset.height, width: gutterBandWidth, height: rect.height)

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

    private func lineCharStart(for index: Int, in text: NSString) -> Int {
        var pos = 0
        for i in 0..<index {
            let tabCount = lines[i].depth
            pos += tabCount + lines[i].node.text.utf16.count + 1 // +1 for newline
        }
        let tabCount = lines[index].depth
        return pos + tabCount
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
            let lineStart = lineCharStart(for: index, in: text)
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
    /// The scroll view whose text these dots sit beside. They're not inside it: a scroll view lays out its own
    /// subviews, so an overlay added to it never gets a size.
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
            let lineStart = lineCharStart(for: index, in: text)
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

    private func lineCharStart(for index: Int, in text: NSString) -> Int {
        var pos = 0
        for i in 0..<index {
            pos += lines[i].depth + lines[i].node.text.utf16.count + 1
        }
        return pos + lines[index].depth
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
            let lineStart = lineCharStart(for: index, in: text)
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
        // Tab/Shift-Tab handled by doCommand
        super.keyDown(with: event)
    }
}

// MARK: - NSViewRepresentable

struct PlainTextEditorView: NSViewRepresentable {
    let file: InstructionFile
    let project: Project
    let visibleRoot: AMNode

    func makeCoordinator() -> Coordinator { Coordinator(view: self) }

    func makeNSView(context: Context) -> NSView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView

        let tv = AMEditorTextView(frame: textView.frame, textContainer: textView.textContainer)
        tv.coordinator = context.coordinator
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
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.heightTracksTextView = false
        tv.delegate = context.coordinator

        // Gutter
        let gutter = AMGutterView(scrollView: scrollView, orientation: .verticalRuler)
        gutter.onToggle = { [weak coordinator = context.coordinator] node in
            coordinator?.toggleExpanded(node)
        }
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        // Replacing the document view leaves the ruler without a client, and a ruler with no client draws nothing.
        gutter.clientView = tv

        // The dots sit in a container next to the scroll view, over its right edge.
        let dots = AMDotsView()
        dots.host = scrollView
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

        // Scrolling moves the text under the dots, so they're drawn again as it happens.
        scrollView.contentView.postsBoundsChangedNotifications = true
        context.coordinator.scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak dots] _ in
            dots?.needsDisplay = true
            dots?.rebuildTrackingAreas()
        }

        context.coordinator.textView = tv
        context.coordinator.gutter = gutter
        context.coordinator.dotsView = dots
        context.coordinator.scrollView = scrollView

        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.view = self
        context.coordinator.syncContent()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate {
        var view: PlainTextEditorView
        weak var textView: AMEditorTextView?
        weak var gutter: AMGutterView?
        weak var dotsView: AMDotsView?
        /// Watches the scroll position so the dots stay beside their lines.
        var scrollObserver: Any?
        weak var scrollView: NSScrollView?

        private var suppressSync = false
        private var burstLineID: String?
        private var burstSnapshot: FileSnapshot?
        private var burstTimer: Timer?

        init(view: PlainTextEditorView) {
            self.view = view
        }

        // MARK: Sync model → view

        func syncContent() {
            guard let tv = textView, !suppressSync else { return }
            let lines = visibleEditorLines(under: view.visibleRoot)
            let text = toPlainText(lines)

            if tv.string != text {
                let sel = tv.selectedRanges
                tv.string = text
                applyAttributedStyles(to: tv, lines: lines)
                // Restore selection if still valid
                let len = (tv.string as NSString).length
                let clampedSel = sel.map { value -> NSValue in
                    var r = value.rangeValue
                    r.location = min(r.location, len)
                    r.length = min(r.length, len - r.location)
                    return NSValue(range: r)
                }
                tv.selectedRanges = clampedSel
            } else {
                applyAttributedStyles(to: tv, lines: lines)
            }

            gutter?.lines = lines
            gutter?.needsDisplay = true
            dotsView?.lines = lines
            dotsView?.needsDisplay = true
            dotsView?.rebuildTrackingAreas()

            syncFocusRequest()
        }

        private func applyAttributedStyles(to tv: NSTextView, lines: [EditorLine]) {
            guard let storage = tv.textStorage else { return }
            let linkedTexts = linkedNodeTexts()
            let text = storage.string as NSString

            storage.beginEditing()
            // Reset everything
            let fullRange = NSRange(location: 0, length: text.length)
            storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: fullRange)
            storage.addAttribute(.font, value: NSFont.systemFont(ofSize: NSFont.systemFontSize + 1), range: fullRange)

            // Per-line styles
            var charPos = 0
            for line in lines {
                let tabCount = line.depth
                let textLen = line.node.text.utf16.count
                let lineLen = tabCount + textLen
                let textStart = charPos + tabCount
                let textRange = NSRange(location: textStart, length: textLen)

                if textLen > 0 {
                    if linkedTexts.contains(line.node.text) {
                        storage.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: textRange)
                    } else {
                        // Highlight [[...]] patterns in blue
                        let lineStr = line.node.text
                        if let regex = try? NSRegularExpression(pattern: #"\[\[([^\]]+)\]\]"#) {
                            let lineRange = NSRange(lineStr.startIndex..., in: lineStr)
                            regex.enumerateMatches(in: lineStr, range: lineRange) { match, _, _ in
                                guard let m = match else { return }
                                // Convert match range from line-local to storage-global
                                let localStart = m.range.location
                                let localLen = m.range.length
                                // Count UTF-16 units before match in line
                                let prefix = (lineStr as NSString).substring(to: localStart)
                                let utf16Offset = prefix.utf16.count
                                storage.addAttribute(.foregroundColor, value: NSColor.systemBlue,
                                    range: NSRange(location: textStart + utf16Offset, length: localLen))
                            }
                        }
                    }
                }

                charPos += lineLen + 1 // +1 for newline (except last, but fine to overshoot)
            }
            storage.endEditing()
        }

        private func linkedNodeTexts() -> Set<String> {
            var result = Set<String>()
            guard let regex = try? NSRegularExpression(pattern: #"\[\[([^\]]+)\]\]"#) else { return result }
            for f in view.project.files {
                f.root.forEach { node in
                    let range = NSRange(node.text.startIndex..., in: node.text)
                    regex.enumerateMatches(in: node.text, range: range) { match, _, _ in
                        guard let match, let r = Range(match.range(at: 1), in: node.text) else { return }
                        result.insert(String(node.text[r]))
                    }
                }
            }
            return result
        }

        private func syncFocusRequest() {
            guard let tv = textView,
                  let request = view.project.editor.focusRequest,
                  request.serial != handledFocusSerial
            else { return }
            handledFocusSerial = request.serial

            let lines = visibleEditorLines(under: view.visibleRoot)
            guard let idx = lines.firstIndex(where: { $0.node.id == request.nodeID }) else { return }

            let text = tv.string as NSString
            var charPos = 0
            for i in 0..<idx {
                charPos += lines[i].depth + lines[i].node.text.utf16.count + 1
            }
            charPos += lines[idx].depth

            let location: Int
            switch request.caret {
            case .start: location = charPos
            case .end: location = charPos + lines[idx].node.text.utf16.count
            case .offset(let n): location = charPos + min(n, lines[idx].node.text.utf16.count)
            }

            let clamped = min(location, text.length)
            if tv.window?.firstResponder !== tv {
                tv.window?.makeFirstResponder(tv)
            }
            tv.setSelectedRange(NSRange(location: clamped, length: 0))
            tv.scrollRangeToVisible(NSRange(location: clamped, length: 0))
        }

        private var handledFocusSerial = -1

        // MARK: Expand/collapse

        func toggleExpanded(_ node: AMNode) {
            let file = view.file
            view.project.performUndoable(in: file, actionName: "Expand/Collapse") {
                node.isExpanded.toggle()
            }
        }

        // MARK: NSTextViewDelegate

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            // Before the first keystroke in a burst, capture the snapshot
            if let lineID = lineIDAtCursor(in: textView) {
                if burstLineID != lineID {
                    // New burst: commit any previous burst undo, start fresh
                    flushBurst()
                    burstLineID = lineID
                    burstSnapshot = view.file.undoSnapshot(
                        focusedLineID: lineID,
                        includesStatus: false
                    )
                }
                // Reset the burst timer
                burstTimer?.invalidate()
                burstTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                    self?.flushBurst()
                }
            }
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            suppressSync = true
            defer { suppressSync = false }

            let newText = tv.string
            view.file.applyEditorText(newText, visibleRoot: view.visibleRoot)

            // Re-apply styles without replacing string
            let lines = visibleEditorLines(under: view.visibleRoot)
            applyAttributedStyles(to: tv, lines: lines)
            gutter?.lines = lines
            gutter?.needsDisplay = true
            dotsView?.lines = lines
            dotsView?.needsDisplay = true

            updateFocusFromCursor(in: tv)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            updateFocusFromCursor(in: tv)
        }

        private func updateFocusFromCursor(in tv: NSTextView) {
            let lines = visibleEditorLines(under: view.visibleRoot)
            let cursorPos = tv.selectedRanges.first?.rangeValue.location ?? 0
            let text = tv.string as NSString

            var charPos = 0
            for line in lines {
                let lineLen = line.depth + line.node.text.utf16.count
                if cursorPos >= charPos && cursorPos <= charPos + lineLen {
                    if view.project.editor.focusedNodeID != line.node.id {
                        view.project.editor.focusedNodeID = line.node.id
                    }
                    return
                }
                charPos += lineLen + 1
            }
        }

        private func lineIDAtCursor(in tv: NSTextView) -> String? {
            let lines = visibleEditorLines(under: view.visibleRoot)
            let cursorPos = tv.selectedRanges.first?.rangeValue.location ?? 0
            let text = tv.string as NSString

            var charPos = 0
            for line in lines {
                let lineLen = line.depth + line.node.text.utf16.count
                if cursorPos >= charPos && cursorPos <= charPos + lineLen {
                    return line.node.lineID
                }
                charPos += lineLen + 1
            }
            return nil
        }

        private func flushBurst() {
            burstTimer?.invalidate()
            burstTimer = nil
            guard let snapshot = burstSnapshot, let lineID = burstLineID else { return }
            burstSnapshot = nil
            burstLineID = nil

            let file = view.file
            let project = view.project
            let current = file.currentState().lines
            guard snapshot.records != current else { return }
            project.registerUndo(restoring: snapshot, in: file, actionName: "Typing")
        }

        // MARK: Inline ghost completion

        private static let ghostKey = NSAttributedString.Key("am.ghostCompletion")
        private var isInsertingGhost = false

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            []
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                if hasGhostText(in: textView) {
                    acceptGhost(in: textView)
                    return true
                }
                // Tab = indent: increase depth of line at cursor
                indentLines(in: textView, delta: 1)
                return true
            }
            if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                // Shift-Tab = dedent
                indentLines(in: textView, delta: -1)
                return true
            }
            return false
        }

        private func indentLines(in tv: NSTextView, delta: Int) {
            let sel = tv.selectedRange()
            let text = tv.string as NSString
            let lineRange = text.lineRange(for: sel)
            var chars = text.substring(with: lineRange)
            var lines = chars.components(separatedBy: "\n")
            // Remove trailing empty string from split
            if lines.last == "" { lines.removeLast() }
            lines = lines.map { line in
                if delta > 0 {
                    return "\t" + line
                } else if line.hasPrefix("\t") {
                    return String(line.dropFirst())
                }
                return line
            }
            let newChunk = lines.joined(separator: "\n") + (chars.hasSuffix("\n") ? "\n" : "")
            if tv.shouldChangeText(in: lineRange, replacementString: newChunk) {
                tv.textStorage?.replaceCharacters(in: lineRange, with: newChunk)
                tv.didChangeText()
                let newLen = (newChunk as NSString).length
                let newSel = NSRange(location: lineRange.location, length: newLen - (chars.hasSuffix("\n") ? 1 : 0))
                tv.setSelectedRange(NSRange(location: min(sel.location + delta, text.length), length: 0))
            }
        }

        // MARK: Ghost autocomplete

        private func tryShowInlineCompletion(in textView: NSTextView) {
            guard !isInsertingGhost else { return }
            let cursorPos = textView.selectedRange().location
            guard cursorPos >= 2 else { return }
            let text = textView.string
            let textUpToCursor = String(text.prefix(cursorPos))
            guard let openRange = textUpToCursor.range(of: "[[", options: .backwards) else { return }
            let afterOpen = String(textUpToCursor[openRange.upperBound...])
            guard !afterOpen.contains("]]"), !afterOpen.contains("\n") else { return }

            let allTexts = view.project.files.flatMap { f -> [String] in
                var result: [String] = []
                f.root.forEach { if !$0.text.isEmpty { result.append($0.text) } }
                return result
            }
            guard let best = allTexts.first(where: {
                $0.lowercased().hasPrefix(afterOpen.lowercased())
            }) else { return }
            let suffix = String(best.dropFirst(afterOpen.count)) + "]]"
            guard !suffix.isEmpty else { return }

            let ghostAttr = NSAttributedString(string: suffix, attributes: [
                .foregroundColor: NSColor.tertiaryLabelColor,
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize + 1),
                Coordinator.ghostKey: true
            ])
            isInsertingGhost = true
            textView.textStorage?.insert(ghostAttr, at: cursorPos)
            textView.setSelectedRange(NSRange(location: cursorPos, length: 0))
            isInsertingGhost = false
        }

        private func removeGhost(from textView: NSTextView) {
            guard let storage = textView.textStorage, storage.length > 0 else { return }
            var rangesToRemove: [NSRange] = []
            storage.enumerateAttribute(Coordinator.ghostKey, in: NSRange(location: 0, length: storage.length), options: []) { val, range, _ in
                if val != nil { rangesToRemove.append(range) }
            }
            guard !rangesToRemove.isEmpty else { return }
            isInsertingGhost = true
            for range in rangesToRemove.reversed() { storage.deleteCharacters(in: range) }
            isInsertingGhost = false
        }

        private func hasGhostText(in textView: NSTextView) -> Bool {
            guard let storage = textView.textStorage, storage.length > 0 else { return false }
            var found = false
            storage.enumerateAttribute(Coordinator.ghostKey, in: NSRange(location: 0, length: storage.length), options: []) { val, _, stop in
                if val != nil { found = true; stop.pointee = true }
            }
            return found
        }

        private func acceptGhost(in textView: NSTextView) {
            guard let storage = textView.textStorage, storage.length > 0 else { return }
            isInsertingGhost = true
            var ghostEnd = 0
            storage.enumerateAttribute(Coordinator.ghostKey, in: NSRange(location: 0, length: storage.length), options: []) { val, range, _ in
                if val != nil {
                    storage.removeAttribute(Coordinator.ghostKey, range: range)
                    storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
                    ghostEnd = NSMaxRange(range)
                }
            }
            textView.setSelectedRange(NSRange(location: ghostEnd, length: 0))
            isInsertingGhost = false
            // Trigger onChange to update model
            if let notification = Notification(name: NSText.didChangeNotification, object: textView) as Notification? {
                textDidChange(notification)
            }
        }
    }
}
