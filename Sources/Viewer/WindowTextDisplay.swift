import AppKit

final class WindowTextDisplay: RemoteDisplay, NSTextInputClient {
    override var alignsFitToPixels: Bool { true }
    override var coalescesPointerMoves: Bool { true }

    var usesLocalInput = true {
        didSet {
            if !usesLocalInput { cancelComposition() }
        }
    }

    private var marked = NSAttributedString()
    private var selection = NSRange(location: 0, length: 0)
    private var inputOrigin = CGPoint(x: 14, y: 14)
    private var interpreting: NSEvent?
    private var sentCommand = false

    override func keyDown(with event: NSEvent) {
        guard usesLocalInput, send != nil,
              event.modifierFlags.intersection([.command, .control]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        interpreting = event
        sentCommand = false
        let handled = inputContext?.handleEvent(event) == true
        interpreting = nil
        if !handled && !sentCommand { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        if usesLocalInput, inputContext?.handleEvent(event) == true { return }
        inputOrigin = convert(event.locationInWindow, from: nil)
        inputContext?.invalidateCharacterCoordinates()
        super.mouseDown(with: event)
    }

    override func releaseInput() {
        cancelComposition()
        super.releaseInput()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard hasMarkedText() else { return }
        let rect = compositionRect
        NSColor.fleetBackground.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (marked.string as NSString).draw(in: rect.insetBy(dx: 5, dy: 2), withAttributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue, .paragraphStyle: style
        ])
    }

    private var compositionRect: CGRect {
        let available = max(1, bounds.width - 12)
        let textWidth = (marked.string as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        let width = min(available, max(12, textWidth + 10))
        let x = min(max(6, bounds.width - width - 6), max(6, inputOrigin.x))
        let y = min(max(6, bounds.height - 26), max(6, inputOrigin.y + 4))
        return CGRect(x: x, y: y, width: width, height: 20)
    }

    func hasMarkedText() -> Bool { marked.length != 0 }
    func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: marked.length) }
    func selectedRange() -> NSRange { selection }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let next = attributed(string)
        marked = next
        let location = min(selectedRange.location, next.length)
        selection = NSRange(location: location, length: min(selectedRange.length, next.length - location))
        sentCommand = true
        needsDisplay = true
        inputContext?.invalidateCharacterCoordinates()
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        sentCommand = true
        let text = attributed(string).string
        clearComposition()
        sendCommittedText(text)
    }

    func unmarkText() {
        guard hasMarkedText() else { return }
        insertText(marked, replacementRange: markedRange())
    }

    override func doCommand(by selector: Selector) {
        guard let interpreting else { return }
        sentCommand = true
        if hasMarkedText(), selector == #selector(NSResponder.cancelOperation(_:)) {
            cancelComposition()
        } else {
            super.keyDown(with: interpreting)
        }
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound, range.location < marked.length else { return nil }
        let available = NSRange(location: range.location, length: min(range.length, marked.length - range.location))
        actualRange?.pointee = available
        return marked.attributedSubstring(from: available)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let location = min(range.location, marked.length)
        actualRange?.pointee = NSRange(location: location, length: min(range.length, marked.length - location))
        guard let window else { return .zero }
        return window.convertToScreen(convert(compositionRect, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { selection.location }

    private func attributed(_ value: Any) -> NSAttributedString {
        if let value = value as? NSAttributedString { return value }
        return NSAttributedString(string: value as? String ?? "")
    }

    private func cancelComposition() {
        guard hasMarkedText() else { return }
        clearComposition()
        inputContext?.discardMarkedText()
    }

    private func clearComposition() {
        marked = NSAttributedString()
        selection = NSRange(location: 0, length: 0)
        needsDisplay = true
    }
}
