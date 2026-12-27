import AppKit

// This client owns only the local preedit. It has no access to Chrome's
// document, its selection, or the clipboard.
@MainActor final class InputComposer: NSObject, @preconcurrency NSTextInputClient {
    lazy var context = NSTextInputContext(client: self)
    var commit: ((String) -> Void)?
    var display: ((String) -> Void)?
    var screenRect: (() -> NSRect)?
    private var marked = NSAttributedString()
    private var selection = NSRange(location: 0, length: 0)
    private var discarding = false

    static func issue(with text: String) -> String? {
        // The host validates the target before every BMP scalar. Keep each
        // commit atomic on the wire and never silently truncate or split it.
        guard text.unicodeScalars.allSatisfy({ $0.value <= 0xffff }),
              text.rangeOfCharacter(from: .controlCharacters) == nil else {
            return "含有无法发送的字符，请改用内嵌桌面。"
        }
        return text.utf16.count <= 64 ? nil : "这段文字过长，请分段输入。"
    }

    func discard() {
        guard hasMarkedText() else { return }
        discarding = true
        unmarkText()
        context.discardMarkedText()
        discarding = false
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard !discarding else { return }
        unmarkText()
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        if !text.isEmpty { commit?(text) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !discarding else { return }
        marked = string as? NSAttributedString ?? NSAttributedString(string: string as? String ?? "")
        let start = min(selectedRange.location, marked.length)
        selection = NSRange(location: start, length: min(selectedRange.length, marked.length - start))
        display?(marked.string)
    }

    func unmarkText() {
        guard hasMarkedText() else { return }
        marked = NSAttributedString()
        selection = NSRange(location: 0, length: 0)
        display?("")
    }

    func hasMarkedText() -> Bool { marked.length > 0 }
    func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: marked.length) }
    func selectedRange() -> NSRange { selection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound else { return nil }
        let part = NSIntersectionRange(range, NSRange(location: 0, length: marked.length))
        guard part.length > 0 else { return nil }
        actualRange?.pointee = part
        return marked.attributedSubstring(from: part)
    }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        return screenRect?() ?? .zero
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    // Editing commands during composition belong to the local IME.
    func doCommand(by selector: Selector) {}
}

@MainActor final class InputLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func show(_ text: String, in view: NSView, at point: NSPoint) {
        if text.isEmpty { removeFromSuperview(); return }
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = true
        backgroundColor = .windowBackgroundColor
        textColor = .labelColor
        lineBreakMode = .byTruncatingTail
        maximumNumberOfLines = 1
        stringValue = text
        sizeToFit()
        frame.size.width = min(frame.width + 6, view.bounds.width - 24)
        frame.origin = NSPoint(x: max(12, min(point.x, view.bounds.width - frame.width - 12)),
                               y: max(12, min(point.y, view.bounds.height - frame.height - 12)))
        if superview == nil { view.addSubview(self) }
    }
}
