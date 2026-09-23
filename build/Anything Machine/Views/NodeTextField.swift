import AppKit
import SwiftUI

final class OutlineTextField: NSTextField {
    var onFocus: (() -> Void)?
    var onMoveToWindow: (() -> Void)?
    var onLinkClick: ((String) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onMoveToWindow?() }
    }

    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else {
            super.mouseDown(with: event)
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        if let link = findLinkText(at: localPoint) {
            onLinkClick?(link)
        } else {
            super.mouseDown(with: event)
        }
    }

    private func findLinkText(at point: CGPoint) -> String? {
        let attributed = attributedStringValue
        let text = attributed.string as NSString
        guard text.length > 0 else { return nil }

        // Build a temporary layout to find which character was clicked.
        let storage = NSTextStorage(attributedString: attributed)
        let container = NSTextContainer(size: CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        let glyphRange = layoutManager.glyphRange(for: container)
        let usedRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)
        // Account for vertical centering in the cell.
        let yOffset = max(0, (bounds.height - usedRect.height) / 2)
        let adjustedPoint = CGPoint(x: point.x, y: point.y - yOffset)

        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(for: adjustedPoint, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        guard charIndex < text.length else { return nil }

        let pattern = #"\[\[([^\]]+)\]\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(location: 0, length: text.length)
        for match in regex.matches(in: text as String, range: range) {
            if NSLocationInRange(charIndex, match.range) {
                let innerRange = match.range(at: 1)
                return innerRange.location != NSNotFound ? text.substring(with: innerRange) : nil
            }
        }
        return nil
    }
}

/// Returns an attributed string for a node's text.
/// When `isLinked` is true (something else links to this node via [[...]]), the entire text is blue.
/// Otherwise, any [[...]] patterns within the text are highlighted blue.
func nodeAttributedText(_ text: String, isLinked: Bool = false) -> NSAttributedString {
    let baseFont = NSFont.systemFont(ofSize: NSFont.systemFontSize + 1)
    let baseColor: NSColor = isLinked ? .systemBlue : .labelColor
    let result = NSMutableAttributedString(
        string: text,
        attributes: [.font: baseFont, .foregroundColor: baseColor]
    )
    guard !isLinked else { return result }
    let pattern = #"\[\[([^\]]+)\]\]"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
    let range = NSRange(text.startIndex..., in: text)
    regex.enumerateMatches(in: text, range: range) { match, _, _ in
        guard let matchRange = match?.range else { return }
        result.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: matchRange)
    }
    return result
}

/// A borderless, single-line text field that reports outline editing keys
/// (Return, Tab, Shift-Tab, arrows, Delete) instead of handling them itself.
struct NodeTextField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let focusRequest: FocusRequest?
    /// Node texts available for [[link]] autocomplete.
    var completionItems: [String] = []
    /// True when another node links to this one via [[...]]; renders text in blue.
    var isLinked: Bool = false
    let onChange: (String) -> Void
    let onFocus: () -> Void
    let onCommand: (EditorKeyCommand, Int) -> Bool
    /// Called when the user command-clicks a [[link]] in the text.
    var onLinkClick: ((String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> OutlineTextField {
        let field = OutlineTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize + 1)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        // The project registers undo steps for every change to the tree, typing included.
        // Leaving the field editor's own undo on would mix per-character steps with those.
        field.cell?.allowsUndo = false
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: OutlineTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        field.onFocus = { coordinator.parent.onFocus() }
        field.onLinkClick = onLinkClick
        field.onMoveToWindow = { [weak field] in
            guard let field else { return }
            coordinator.applyPendingFocus(to: field)
        }
        field.placeholderString = placeholder
        // Only update display when not actively editing; the field editor owns content during editing.
        if field.currentEditor() == nil {
            if field.stringValue != text {
                field.stringValue = text
            }
            field.attributedStringValue = nodeAttributedText(text, isLinked: isLinked)
        }
        if let focusRequest, coordinator.handledSerial != focusRequest.serial {
            coordinator.pendingFocus = focusRequest
            DispatchQueue.main.async {
                coordinator.applyPendingFocus(to: field)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NodeTextField
        var handledSerial = -1
        var pendingFocus: FocusRequest?
        private var isInsertingGhost = false
        private static let ghostKey = NSAttributedString.Key("am.ghostCompletion")

        init(parent: NodeTextField) {
            self.parent = parent
        }

        func applyPendingFocus(to field: NSTextField) {
            guard let request = pendingFocus, let window = field.window else { return }
            pendingFocus = nil
            handledSerial = request.serial

            if field.currentEditor() == nil {
                window.makeFirstResponder(field)
            }
            guard let editor = field.currentEditor() else { return }

            let text = field.stringValue
            let location = switch request.caret {
            case .start: 0
            case .end: text.utf16.count
            case .offset(let characters): String(text.prefix(max(characters, 0))).utf16.count
            }
            editor.selectedRange = NSRange(location: location, length: 0)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            guard !isInsertingGhost else { return }
            let editor = field.currentEditor() as? NSTextView
            if let editor { removeGhost(from: editor) }
            parent.onChange(field.stringValue)
            if let editor { tryShowInlineCompletion(in: editor) }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView {
                removeGhost(from: editor)
            }
            // Reset display to clean model text, preventing ghost chars from rendering after editing ends.
            field.attributedStringValue = nodeAttributedText(parent.text, isLinked: parent.isLinked)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let range = textView.selectedRange()
            let string = textView.string as NSString
            let caret = string.substring(to: min(range.location, string.length)).count

            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                removeGhost(from: textView)
                return parent.onCommand(.newLine, caret)
            case #selector(NSResponder.insertTab(_:)):
                if hasGhostText(in: textView) {
                    acceptGhost(in: textView, control: control)
                    return true
                }
                return parent.onCommand(.indent, caret)
            case #selector(NSResponder.moveUp(_:)):
                removeGhost(from: textView)
                return parent.onCommand(.focusPrevious, caret)
            case #selector(NSResponder.moveDown(_:)):
                removeGhost(from: textView)
                return parent.onCommand(.focusNext, caret)
            case #selector(NSResponder.deleteBackward(_:)):
                removeGhost(from: textView)
                guard range.length == 0, range.location == 0 else { return false }
                return parent.onCommand(.outdent, caret)
            case #selector(NSResponder.cancelOperation(_:)):
                removeGhost(from: textView)
                return parent.onCommand(.escape, caret)
            default:
                return false
            }
        }

        // MARK: - Inline ghost completion

        private func tryShowInlineCompletion(in textView: NSTextView) {
            let cursorPos = textView.selectedRange().location
            guard cursorPos >= 2 else { return }
            let text = textView.string
            let textUpToCursor = String(text.prefix(cursorPos))

            guard let openRange = textUpToCursor.range(of: "[[", options: .backwards) else { return }
            let afterOpen = String(textUpToCursor[openRange.upperBound...])
            guard !afterOpen.contains("]]") else { return }

            guard let best = parent.completionItems.first(where: {
                $0.lowercased().hasPrefix(afterOpen.lowercased()) && $0 != parent.text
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
            for range in rangesToRemove.reversed() {
                storage.deleteCharacters(in: range)
            }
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

        private func acceptGhost(in textView: NSTextView, control: NSControl) {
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
            if let field = control as? NSTextField {
                parent.onChange(field.stringValue)
            }
        }
    }
}
