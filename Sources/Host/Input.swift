import AppKit
import ApplicationServices

final class WindowInput {
    private let id: CGWindowID
    private let pid: pid_t
    private let systemAccessibility = AXUIElementCreateSystemWide()
    private var frame = CGRect.zero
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

    func setFrame(_ frame: CGRect, width: Int, height: Int) {
        self.frame = frame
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

    private func targetWindow(in app: AXUIElement) -> AXUIElement? {
        guard let current = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              current[kCGWindowOwnerPID as String] as? pid_t == pid,
              current[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = current[kCGWindowBounds as String] as? [String: CGFloat],
              let currentFrame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        var matches = windows.filter { element in
            guard let rect = geometry(element),
                  abs(rect.minX - currentFrame.minX) <= 4, abs(rect.minY - currentFrame.minY) <= 4,
                  abs(rect.width - currentFrame.width) <= 4, abs(rect.height - currentFrame.height) <= 4 else { return false }
            return true
        }
        if matches.count > 1, let title = current[kCGWindowName as String] as? String, !title.isEmpty {
            let titled = matches.filter { (attribute($0, kAXTitleAttribute) as? String) == title }
            if !titled.isEmpty { matches = titled }
        }
        if matches.count > 1, let focused = attribute(app, kAXFocusedWindowAttribute),
           let currentFocused = matches.first(where: { CFEqual($0, focused) }) {
            return currentFocused
        }
        return matches.first
    }

    private func pointerHitsTarget(_ point: CGPoint) -> Bool {
        if windowsAtPoint(point) == id { return true }

        // A system overlay can cover a point in the window list without receiving mouse input there.
        var element: AXUIElement?
        var owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(systemAccessibility, Float(point.x), Float(point.y), &element) == .success,
              let element, AXUIElementGetPid(element, &owner) == .success, owner == pid,
              let window = targetWindow(in: AXUIElementCreateApplication(pid)) else { return false }
        if CFEqual(element, window) { return true }
        guard let hitWindow = attribute(element, kAXWindowAttribute) else { return false }
        return CFEqual(hitWindow, window)
    }

    private func focusWindow() -> Bool {
        guard AXIsProcessTrusted(), let application = NSRunningApplication(processIdentifier: pid) else { return false }
        let app = AXUIElementCreateApplication(pid)
        guard let window = targetWindow(in: app) else { return false }
        if let focused = attribute(app, kAXFocusedWindowAttribute),
           application.isActive && CFEqual(focused, window) { return true }
        application.activate(options: [])
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
        guard let focused = attribute(app, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(focused, window)
    }

    private func pointerLocation(x: Int, y: Int) -> CGPoint? {
        guard AXIsProcessTrusted(), width > 0, height > 0,
              x >= 0, y >= 0, x < width, y < height else { return nil }
        return CGPoint(x: frame.minX + CGFloat(x) * frame.width / CGFloat(width),
                       y: frame.minY + CGFloat(y) * frame.height / CGFloat(height))
    }

    func pointer(mask: UInt8, x: Int, y: Int) {
        guard let point = pointerLocation(x: x, y: y) else { return }
        let buttons = mask & 7
        let pressed = buttons & ~heldButtons
        let released = heldButtons & ~buttons
        if heldButtons == 0 && !pointerHitsTarget(point) {
            guard pressed != 0 || mask & 24 != 0 else { return }
            _ = focusWindow()
            guard pointerHitsTarget(point) else { return }
        }

        // Deliver mouse events at the same position as the remote system cursor.
        _ = CGWarpMouseCursorPosition(point)
        if released != 0 {
            postButtons(released, down: false, at: point)
            heldButtons &= ~released
        }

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
        if mask & 24 != 0 {
            postScroll(at: point, units: .line, deltaX: 0, deltaY: mask & 8 != 0 ? 1 : -1)
        }
        lastPoint = point
    }

    func scroll(x: Int, y: Int, deltaX: Int32, deltaY: Int32) {
        guard deltaX != 0 || deltaY != 0, let point = pointerLocation(x: x, y: y) else { return }
        if !pointerHitsTarget(point) {
            _ = focusWindow()
            guard pointerHitsTarget(point) else { return }
        }
        _ = CGWarpMouseCursorPosition(point)
        postScroll(at: point, units: .pixel, deltaX: deltaX, deltaY: deltaY)
        lastPoint = point
    }

    private func postScroll(at point: CGPoint, units: CGScrollEventUnit, deltaX: Int32, deltaY: Int32) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: deltaX == 0 ? 1 : 2,
                                  wheel1: deltaY, wheel2: deltaX, wheel3: 0) else { return }
        event.location = point
        event.flags = flags
        event.post(tap: .cghidEventTap)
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

    private static let shiftedAnsi: [String: String] = [
        "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/"
    ]

    private func translate(_ symbol: UInt32) -> (UInt16, [UInt16])? {
        if let code = specialKeys.first(where: { $0.value == symbol })?.key { return (code, []) }
        let value = symbol & 0xff000000 == 0x01000000 ? symbol & 0x00ffffff : symbol
        guard let scalar = UnicodeScalar(value), symbol < 0xff00 || symbol & 0xff000000 == 0x01000000 else {
            return nil
        }
        let text = String(scalar)
        let lower = text.lowercased()
        let keyName = Self.shiftedAnsi[lower] ?? lower
        let code = ansiKeys.first(where: { $0.value == keyName })?.key
        if !flags.intersection([.maskCommand, .maskControl]).isEmpty {
            guard let code else { return nil }
            return (code, [])
        }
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
