import AppKit
import ApplicationServices

final class WindowInput {
    private let id: CGWindowID
    private let pid: pid_t
    private var frame = CGRect.zero
    private var title = ""
    private var width = 0
    private var height = 0
    private var heldButtons: UInt8 = 0
    private var modifiers = Set<UInt32>()
    private var heldKeys: [UInt32: (UInt16, [UInt16])] = [:]
    private var lastPoint = CGPoint.zero
    private var lastClick: (Date, CGPoint, UInt8, Int)?
    private var clickCount = 1

    init(id: CGWindowID, pid: pid_t) {
        self.id = id
        self.pid = pid
    }

    func setFrame(_ frame: CGRect, title: String, width: Int, height: Int) {
        self.frame = frame
        self.title = title
        self.width = width
        self.height = height
    }

    private var flags: CGEventFlags {
        var result: CGEventFlags = []
        if modifiers.contains(0xffe1) || modifiers.contains(0xffe2) { result.insert(.maskShift) }
        if modifiers.contains(0xffe3) || modifiers.contains(0xffe4) { result.insert(.maskControl) }
        if modifiers.contains(0xffe9) || modifiers.contains(0xffea) { result.insert(.maskAlternate) }
        if modifiers.contains(0xffe7) || modifiers.contains(0xffe8) { result.insert(.maskCommand) }
        return result
    }

    private func windowsAtPoint(_ point: CGPoint) -> CGWindowID? {
        let items = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        for item in items {
            guard let layer = item[kCGWindowLayer as String] as? Int, layer >= 0,
                  let number = item[kCGWindowNumber as String] as? UInt32,
                  let bounds = item[kCGWindowBounds as String] as? [String: CGFloat],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  rect.contains(point) else { continue }
            return number
        }
        return nil
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func geometry(_ window: AXUIElement) -> CGRect? {
        guard let position = attribute(window, kAXPositionAttribute),
              let size = attribute(window, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    private func focusWindow() -> Bool {
        guard AXIsProcessTrusted(), let application = NSRunningApplication(processIdentifier: pid) else { return false }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return false }
        let matches = windows.filter { element in
            guard let rect = geometry(element),
                  abs(rect.minX - frame.minX) <= 4, abs(rect.minY - frame.minY) <= 4,
                  abs(rect.width - frame.width) <= 4, abs(rect.height - frame.height) <= 4 else { return false }
            return title.isEmpty || (attribute(element, kAXTitleAttribute) as? String) == title
        }
        guard matches.count == 1, let window = matches.first else { return false }
        if let focused = attribute(app, kAXFocusedWindowAttribute),
           application.isActive && CFEqual(focused, window) { return true }
        application.activate(options: [])
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
        guard let focused = attribute(app, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(focused, window)
    }

    func pointer(mask: UInt8, x: Int, y: Int) {
        guard AXIsProcessTrusted(), width > 0, height > 0, x < width, y < height else { return }
        let point = CGPoint(x: frame.minX + CGFloat(x) * frame.width / CGFloat(width),
                            y: frame.minY + CGFloat(y) * frame.height / CGFloat(height))
        let buttons = mask & 7
        let pressed = buttons & ~heldButtons
        let released = heldButtons & ~buttons
        if released != 0 {
            postButtons(released, down: false, at: point)
            heldButtons &= ~released
        }
        if (pressed != 0 || mask & 24 != 0) && !focusWindow() { return }
        guard heldButtons != 0 || windowsAtPoint(point) == id else { return }

        if pressed != 0 {
            if let click = lastClick, Date().timeIntervalSince(click.0) <= NSEvent.doubleClickInterval,
               hypot(point.x - click.1.x, point.y - click.1.y) <= 4, click.2 == pressed {
                clickCount = click.3 + 1
            } else { clickCount = 1 }
            lastClick = (Date(), point, pressed, clickCount)
            postButtons(pressed, down: true, at: point)
            heldButtons |= pressed
        } else if released == 0 {
            let (type, button): (CGEventType, CGMouseButton)
            switch heldButtons {
            case 0: (type, button) = (.mouseMoved, .left)
            case let value where value & 1 != 0: (type, button) = (.leftMouseDragged, .left)
            case let value where value & 4 != 0: (type, button) = (.rightMouseDragged, .right)
            default: (type, button) = (.otherMouseDragged, .center)
            }
            postMouse(type, button: button, at: point)
        }
        if mask & 24 != 0,
           let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                wheel1: mask & 8 != 0 ? 1 : -1, wheel2: 0, wheel3: 0) {
            scroll.location = point
            scroll.flags = flags
            scroll.post(tap: .cghidEventTap)
        }
        lastPoint = point
    }

    private func postButtons(_ mask: UInt8, down: Bool, at point: CGPoint) {
        if mask & 1 != 0 { postMouse(down ? .leftMouseDown : .leftMouseUp, button: .left, at: point) }
        if mask & 2 != 0 { postMouse(down ? .otherMouseDown : .otherMouseUp, button: .center, at: point) }
        if mask & 4 != 0 { postMouse(down ? .rightMouseDown : .rightMouseUp, button: .right, at: point) }
    }

    private func postMouse(_ type: CGEventType, button: CGMouseButton, at point: CGPoint) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = flags
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        event?.post(tap: .cghidEventTap)
    }

    func key(symbol: UInt32, down: Bool) {
        if modifierKeys.values.contains(symbol) {
            if down { modifiers.insert(symbol) }
            else { modifiers.remove(symbol) }
            return
        }
        if !down {
            if let (code, text) = heldKeys.removeValue(forKey: symbol) { postKey(code, text: text, down: false) }
            return
        }
        guard focusWindow(), let (code, text) = translate(symbol) else { return }
        heldKeys[symbol] = (code, text)
        postKey(code, text: text, down: true)
    }

    private func translate(_ symbol: UInt32) -> (UInt16, [UInt16])? {
        if let code = specialKeys.first(where: { $0.value == symbol })?.key { return (code, []) }
        let value = symbol & 0xff000000 == 0x01000000 ? symbol & 0x00ffffff : symbol
        guard let scalar = UnicodeScalar(value), symbol < 0xff00 || symbol & 0xff000000 == 0x01000000 else {
            return nil
        }
        let text = String(scalar)
        let code = ansiKeys.first(where: { $0.value == text.lowercased() })?.key
        if let code, !flags.intersection([.maskCommand, .maskControl]).isEmpty { return (code, []) }
        return (code ?? 0, Array(text.utf16))
    }

    private func postKey(_ code: UInt16, text: [UInt16], down: Bool) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        if !text.isEmpty { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
        event.postToPid(pid)
    }

    func release() {
        for (code, text) in heldKeys.values { postKey(code, text: text, down: false) }
        heldKeys.removeAll()
        postButtons(heldButtons, down: false, at: lastPoint)
        heldButtons = 0
        modifiers.removeAll()
    }
}
