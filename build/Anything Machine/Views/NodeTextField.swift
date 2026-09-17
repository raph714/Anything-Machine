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

/// Returns an attributed string where [[...]] patterns are highlighted in blue.
func nodeAttributedText(_ text: String) -> NSAttributedString {
    let baseFont = NSFont.systemFont(ofSize: NSFont.systemFontSize + 1)
    let result = NSMutableAttributedString(
        string: text,
        attributes: [.font: baseFont, .foregroundColor: NSColor.labelColor]
    )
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
        if field.stringValue != text {
            field.stringValue = text
        }
        // Show [[link]] highlighting when not actively editing.
        if field.currentEditor() == nil {
            let attributed = nodeAttributedText(text)
            field.attributedStringValue = attributed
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
            parent.onChange(field.stringValue)

            // Trigger [[link]] autocomplete when the cursor is inside an open [[ context.
            if let editor = field.currentEditor() as? NSTextView {
                let cursorPos = editor.selectedRange().location
                if cursorPos > 1 {
                    let textUpToCursor = String(editor.string.prefix(cursorPos))
                    if textUpToCursor.contains("[[") && !textUpToCursor.hasSuffix("]]") {
                        let lastOpen = textUpToCursor.range(of: "[[", options: .backwards)!
                        let afterOpen = String(textUpToCursor[lastOpen.upperBound...])
                        if !afterOpen.contains("]]") {
                            DispatchQueue.main.async { editor.complete(nil) }
                        }
                    }
                }
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let range = textView.selectedRange()
            let string = textView.string as NSString
            let caret = string.substring(to: min(range.location, string.length)).count

            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                return parent.onCommand(.newLine, caret)
            case #selector(NSResponder.insertTab(_:)):
                return parent.onCommand(.indent, caret)
            case #selector(NSResponder.moveUp(_:)):
                return parent.onCommand(.focusPrevious, caret)
            case #selector(NSResponder.moveDown(_:)):
                return parent.onCommand(.focusNext, caret)
            case #selector(NSResponder.deleteBackward(_:)):
                guard range.length == 0, range.location == 0 else { return false }
                return parent.onCommand(.outdent, caret)
            case #selector(NSResponder.cancelOperation(_:)):
                return parent.onCommand(.escape, caret)
            default:
                return false
            }
        }

        /// Provides [[link]] completions shown as inline gray ghost text; Tab accepts.
        func control(_ control: NSControl, textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>) -> [String] {
            let fullText = textView.string
            let textUpToRange = String(fullText.prefix(charRange.location))

            guard let openBracketRange = textUpToRange.range(of: "[[", options: .backwards) else { return [] }
            let afterBracket = String(textUpToRange[openBracketRange.upperBound...])
            guard !afterBracket.contains("]]") else { return [] }

            let nsText = fullText as NSString
            let partialWord = nsText.substring(with: charRange)
            let fullPartial = afterBracket + partialWord

            index.pointee = -1
            return parent.completionItems
                .filter { $0.lowercased().hasPrefix(fullPartial.lowercased()) && $0 != parent.text }
                .map { nodeText in
                    String(nodeText.dropFirst(afterBracket.count)) + "]]"
                }
        }
    }
}
