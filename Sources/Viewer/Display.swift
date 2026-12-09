import AppKit

enum RemoteDisplayZoom: Int, CaseIterable {
    case fit
    case original
    case enlarged

    var title: String {
        switch self {
        case .fit: return localized("适应窗口")
        case .original: return localized("原始像素 · 100%")
        case .enlarged: return localized("放大 · 200%")
        }
    }
}

class RemoteDisplay: NSView {
    var frameImage: DesktopFrame? {
        didSet {
            let resized = oldValue?.width != frameImage?.width || oldValue?.height != frameImage?.height
            if resized {
                cancelPointerMove()
                pan = clamped(pan)
                window?.invalidateCursorRects(for: self)
            }
            frameNeedsDraw = frameImage != nil
            if !resized, let frameImage, let damage = frameImage.changedPixels {
                let viewport = imageViewport
                let rect = viewport.rect
                let scaleX = rect.width / CGFloat(frameImage.width)
                let scaleY = rect.height / CGFloat(frameImage.height)
                let changed = CGRect(x: rect.minX + damage.minX * scaleX, y: rect.minY + damage.minY * scaleY,
                                     width: damage.width * scaleX, height: damage.height * scaleY)
                // Include adjacent samples when the scaled image is filtered.
                let paddingX = viewport.interpolates ? max(1, scaleX * 2) : 0
                let paddingY = viewport.interpolates ? max(1, scaleY * 2) : 0
                let dirty = changed.insetBy(dx: -paddingX, dy: -paddingY).integral.intersection(bounds)
                if !dirty.isEmpty { setNeedsDisplay(dirty) }
            } else {
                needsDisplay = true
            }
        }
    }
    var send: ((Data) -> Void)? {
        didSet {
            if send == nil { cancelPointerMove() }
            if (oldValue == nil) != (send == nil) { window?.invalidateCursorRects(for: self) }
        }
    }
    var supportsPixelScrolling = false {
        didSet {
            if oldValue != supportsPixelScrolling {
                scrollRemainder = 0
                pixelScrollRemainder = .zero
            }
        }
    }
    var onFrameDrawn: (() -> Void)?
    var zoom: RemoteDisplayZoom = .fit {
        didSet {
            pan = .zero
            refreshViewport()
        }
    }
    private var frameNeedsDraw = false
    private var remoteCursor: NSCursor?
    private var pan = CGPoint.zero
    private var dragPoint: CGPoint?
    private var keys: [UInt16: [UInt32]] = [:]
    private var modifierDown = Set<UInt16>()
    private var buttons: UInt8 = 0
    private var lastPoint: (UInt16, UInt16)?
    private var scrollRemainder: CGFloat = 0
    private var pixelScrollRemainder = CGPoint.zero
    private var pointerMove: Task<Void, Never>?
    private var tracking: NSTrackingArea?

    var hasHeldInput: Bool { buttons != 0 || !keys.isEmpty || !modifierDown.isEmpty }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    var alignsFitToPixels: Bool { false }
    var coalescesPointerMoves: Bool { false }

    private var imageSize: CGSize {
        guard let frameImage else { return .zero }
        let width = CGFloat(frameImage.width)
        let height = CGFloat(frameImage.height)
        let scale: CGFloat
        switch zoom {
        case .fit: scale = min(bounds.width / width, bounds.height / height)
        case .original: scale = 1 / (window?.backingScaleFactor ?? 1)
        case .enlarged: scale = 2 / (window?.backingScaleFactor ?? 1)
        }
        return CGSize(width: width * scale, height: height * scale)
    }

    var imageRect: CGRect { imageViewport.rect }

    var imageViewport: (rect: CGRect, interpolates: Bool) {
        let size = imageSize
        let offset = clamped(pan)
        let rect = CGRect(x: (bounds.width - size.width) / 2 + offset.x,
                          y: (bounds.height - size.height) / 2 + offset.y,
                          width: size.width, height: size.height)
        let interpolates = zoom == .fit
        guard let frameImage, window != nil, !interpolates || alignsFitToPixels else { return (rect, interpolates) }

        let backingRect = convertToBacking(rect)
        let scale = (backingRect.width / CGFloat(frameImage.width)).rounded()
        let width = CGFloat(frameImage.width) * scale
        let height = CGFloat(frameImage.height) * scale
        guard scale >= 1, abs(backingRect.width - width) <= 1, abs(backingRect.height - height) <= 1 else {
            return (rect, interpolates)
        }
        // A one-pixel tolerance accounts for the viewport rounding a fitted frame.
        let aligned = CGRect(x: (backingRect.midX - width / 2).rounded(),
                             y: (backingRect.midY - height / 2).rounded(),
                             width: width, height: height)
        return (convertFromBacking(aligned), false)
    }

    private func clamped(_ offset: CGPoint) -> CGPoint {
        let size = imageSize
        let x = max(0, (size.width - bounds.width) / 2)
        let y = max(0, (size.height - bounds.height) / 2)
        return CGPoint(x: min(x, max(-x, offset.x)), y: min(y, max(-y, offset.y)))
    }

    func refreshViewport() {
        pan = clamped(pan)
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func setPointerShape(_ shape: RFBPointerShape?) {
        switch shape {
        case .none:
            remoteCursor = nil
        case .hidden:
            let image = NSImage(size: CGSize(width: 1, height: 1), flipped: false) { _ in true }
            remoteCursor = NSCursor(image: image, hotSpot: .zero)
        case .image(let image, let hotSpot):
            let cursor = NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
            remoteCursor = NSCursor(image: cursor, hotSpot: hotSpot)
        }
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let remoteCursor, send != nil {
            let rect = imageRect.intersection(visibleRect)
            if !rect.isNull, !rect.isEmpty { addCursorRect(rect, cursor: remoteCursor) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        context?.clip(to: dirtyRect)
        defer { context?.restoreGState() }
        NSColor.black.setFill()
        dirtyRect.fill()
        if let frameImage {
            let viewport = imageViewport
            NSImage(cgImage: frameImage.image, size: NSSize(width: frameImage.width, height: frameImage.height))
                .draw(in: viewport.rect, from: .zero, operation: .copy, fraction: 1, respectFlipped: true,
                      hints: viewport.interpolates ? nil : [.interpolation: NSNumber(value: NSImageInterpolation.none.rawValue)])
            if frameNeedsDraw {
                frameNeedsDraw = false
                onFrameDrawn?()
            }
        } else {
            let text = localized("正在等待远端画面…") as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.lightGray, .font: NSFont.systemFont(ofSize: 14)
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                      withAttributes: attributes)
        }
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    private func remotePoint(for event: NSEvent, allowOutside: Bool = false) -> (UInt16, UInt16)? {
        guard let frameImage else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard rect.width > 0, rect.height > 0, rect.contains(point) || allowOutside else { return nil }
        let x = UInt16(max(0, min(frameImage.width - 1, Int((point.x - rect.minX) / rect.width * CGFloat(frameImage.width)))))
        let y = UInt16(max(0, min(frameImage.height - 1, Int((point.y - rect.minY) / rect.height * CGFloat(frameImage.height)))))
        return (x, y)
    }

    private func cancelPointerMove() {
        pointerMove?.cancel()
        pointerMove = nil
    }

    private func pointer(_ event: NSEvent, button: UInt8 = 0, down: Bool? = nil) {
        guard let send, let (x, y) = remotePoint(for: event, allowOutside: buttons != 0) else { return }
        cancelPointerMove()
        lastPoint = (x, y)
        if let down { buttons = down ? buttons | button : buttons & ~button }
        send(pointerMessage(buttons, x: x, y: y))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if zoom != .fit, event.modifierFlags.contains(.option) {
            releaseInput()
            dragPoint = convert(event.locationInWindow, from: nil)
            return
        }
        pointer(event, button: 1, down: true)
    }
    override func mouseUp(with event: NSEvent) {
        if dragPoint != nil { dragPoint = nil; return }
        pointer(event, button: 1, down: false)
    }
    override func rightMouseDown(with event: NSEvent) { pointer(event, button: 4, down: true) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, button: 4, down: false) }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { pointer(event, button: 2, down: true) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { pointer(event, button: 2, down: false) }
    }
    override func mouseMoved(with event: NSEvent) {
        guard coalescesPointerMoves, buttons == 0 else { pointer(event); return }
        guard send != nil, let point = remotePoint(for: event) else { return }
        lastPoint = point
        guard pointerMove == nil else { return }
        pointerMove = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            pointerMove = nil
            if let (x, y) = lastPoint { send?(pointerMessage(0, x: x, y: y)) }
        }
    }
    override func mouseDragged(with event: NSEvent) {
        if let previous = dragPoint {
            let point = convert(event.locationInWindow, from: nil)
            pan.x += point.x - previous.x
            pan.y += point.y - previous.y
            dragPoint = point
            refreshViewport()
        } else {
            pointer(event)
        }
    }
    override func rightMouseDragged(with event: NSEvent) { pointer(event) }
    override func otherMouseDragged(with event: NSEvent) { pointer(event) }

    override func scrollWheel(with event: NSEvent) {
        if zoom != .fit && event.modifierFlags.contains(.option) {
            pan.x += event.scrollingDeltaX
            pan.y += event.scrollingDeltaY
            refreshViewport()
            return
        }
        guard let send, let (x, y) = remotePoint(for: event) else { return }
        if supportsPixelScrolling && event.hasPreciseScrollingDeltas {
            if event.phase.contains(.began) { pixelScrollRemainder = .zero }
            pixelScrollRemainder.x += event.scrollingDeltaX
            pixelScrollRemainder.y += event.scrollingDeltaY
            let deltaX = Int16(clamping: Int(pixelScrollRemainder.x))
            let deltaY = Int16(clamping: Int(pixelScrollRemainder.y))
            pixelScrollRemainder.x.formTruncatingRemainder(dividingBy: 1)
            pixelScrollRemainder.y.formTruncatingRemainder(dividingBy: 1)
            guard deltaX != 0 || deltaY != 0 else { return }
            cancelPointerMove()
            lastPoint = (x, y)
            send(pixelScrollMessage(x: x, y: y, deltaX: deltaX, deltaY: deltaY))
            return
        }
        if event.phase.contains(.began) { scrollRemainder = 0 }
        scrollRemainder += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 12 : event.scrollingDeltaY
        let steps = Int(scrollRemainder)
        scrollRemainder -= CGFloat(steps)
        guard steps != 0 else { return }
        cancelPointerMove()
        lastPoint = (x, y)
        let mask: UInt8 = steps > 0 ? 8 : 16
        let press = pointerMessage(buttons | mask, x: x, y: y)
        let release = pointerMessage(buttons, x: x, y: y)
        var message = Data()
        for _ in 0..<min(12, abs(steps)) {
            message.append(press)
            message.append(release)
        }
        send(message)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), window?.firstResponder === self else { return false }
        // Keep the usual window close and application quit shortcuts local.
        if event.modifierFlags.intersection([.shift, .option, .control]).isEmpty,
           ["w", "q", "1"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "") { return false }
        if event.modifierFlags.contains(.control), event.charactersIgnoringModifiers?.lowercased() == "f" { return false }
        guard send != nil else { return false }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        let symbols = keys[event.keyCode] ?? symbols(for: event)
        keys[event.keyCode] = symbols
        for symbol in symbols { send?(keyMessage(symbol, down: true)) }
    }

    override func keyUp(with event: NSEvent) {
        for symbol in keys.removeValue(forKey: event.keyCode) ?? [] { send?(keyMessage(symbol, down: false)) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard let symbol = modifierKeys[event.keyCode] else { return }
        let flags: [UInt16: NSEvent.ModifierFlags] = [
            56: .shift, 60: .shift, 59: .control, 62: .control,
            58: .option, 61: .option, 55: .command, 54: .command
        ]
        guard let flag = flags[event.keyCode] else { return }
        let down = event.modifierFlags.contains(flag) && !modifierDown.contains(event.keyCode)
        if down { modifierDown.insert(event.keyCode) }
        else if modifierDown.remove(event.keyCode) == nil { return }
        send?(keyMessage(symbol, down: down))
    }

    private func symbols(for event: NSEvent) -> [UInt32] {
        if let symbol = specialKeys[event.keyCode] { return [symbol] }
        let isShortcut = !event.modifierFlags.intersection([.command, .control]).isEmpty
        let text = isShortcut ? event.charactersIgnoringModifiers : event.characters
        return Self.textSymbols(text ?? "")
    }

    nonisolated static func textSymbols(_ text: String) -> [UInt32] {
        text.unicodeScalars.compactMap { scalar in
            switch scalar.value {
            case 0x20...0x7e, 0xa0...0xff: return scalar.value
            case 0x100...0x10ffff: return scalar.value | 0x01000000
            default: return nil
            }
        }
    }

    func sendCommittedText(_ text: String) {
        guard let send else { return }
        let symbols = Self.textSymbols(text)
        guard !symbols.isEmpty else { return }
        let modifiers = modifierDown.compactMap { modifierKeys[$0] }
        var message = Data()
        for symbol in modifiers { message.append(keyMessage(symbol, down: false)) }
        for symbol in symbols {
            message.append(keyMessage(symbol, down: true))
            message.append(keyMessage(symbol, down: false))
        }
        for symbol in modifiers { message.append(keyMessage(symbol, down: true)) }
        send(message)
    }

    func releaseInput() {
        cancelPointerMove()
        for symbol in keys.values.joined() { send?(keyMessage(symbol, down: false)) }
        for code in modifierDown {
            if let symbol = modifierKeys[code] { send?(keyMessage(symbol, down: false)) }
        }
        keys.removeAll()
        modifierDown.removeAll()
        if buttons != 0, let (x, y) = lastPoint { send?(pointerMessage(0, x: x, y: y)) }
        buttons = 0
        lastPoint = nil
        scrollRemainder = 0
        pixelScrollRemainder = .zero
        dragPoint = nil
    }
}
