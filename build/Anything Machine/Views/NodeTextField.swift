import AppKit
import SwiftUI

final class OutlineTextField: NSTextField {
    var onFocus: (() -> Void)?
    var onMoveToWindow: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onMoveToWindow?() }
    }
}

/// A borderless, single-line text field that reports outline editing keys
/// (Return, Tab, Shift-Tab, arrows, Delete) instead of handling them itself.
struct NodeTextField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let focusRequest: FocusRequest?
    let onChange: (String) -> Void
    let onFocus: () -> Void
    let onCommand: (EditorKeyCommand, Int) -> Bool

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
        field.onMoveToWindow = { [weak field] in
            guard let field else { return }
            coordinator.applyPendingFocus(to: field)
        }
        field.placeholderString = placeholder
        if field.stringValue != text {
            field.stringValue = text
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
            case #selector(NSResponder.insertBacktab(_:)):
                return parent.onCommand(.outdent, caret)
            case #selector(NSResponder.moveUp(_:)):
                return parent.onCommand(.focusPrevious, caret)
            case #selector(NSResponder.moveDown(_:)):
                return parent.onCommand(.focusNext, caret)
            case #selector(NSResponder.deleteBackward(_:)):
                guard range.length == 0, range.location == 0 else { return false }
                return parent.onCommand(string.length == 0 ? .deleteEmpty : .mergeWithPrevious, caret)
            case #selector(NSResponder.cancelOperation(_:)):
                return parent.onCommand(.escape, caret)
            default:
                return false
            }
        }
    }
}
