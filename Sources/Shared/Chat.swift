import AppKit

@MainActor
final class SessionChat: NSObject {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 430, height: 320),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let transcript = NSTextView()
    private let field = NSTextField()
    private var write: ((Data) -> Void)?

    init(peer: String, write: @escaping (Data) -> Void) {
        self.write = write
        super.init()
        window.title = localized("聊天 · %1$@", String(describing: peer))
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 320, height: 205)
        transcript.isEditable = false
        transcript.isRichText = false
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = transcript
        field.placeholderString = localized("输入消息")
        let button = NSButton(title: localized("发送"), target: self, action: #selector(send))
        button.keyEquivalent = "\r"
        let entry = NSStackView(views: [field, button])
        let stack = NSStackView(views: [scroll, entry])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = window.contentView!
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            entry.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 85)
        ])
        window.defaultButtonCell = button.cell as? NSButtonCell
        window.center()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
    }

    func received(_ text: String) {
        append(localized("对方"), text)
        if !window.isVisible { show() }
    }

    func disconnect() {
        write = nil
        window.close()
    }

    @objc private func send() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let write else { return }
        let bytes = Data(text.utf8)
        guard bytes.count <= 4096 else {
            NSSound.beep()
            return
        }
        var data = Data([windowChatMessage, 1])
        data.put(UInt32(bytes.count))
        data.append(bytes)
        write(data)
        append(localized("我"), text)
        field.stringValue = ""
    }

    private func append(_ name: String, _ text: String) {
        let display = String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" })
        transcript.string = String((transcript.string + localized("%1$@ · %2$@\n", String(describing: name), String(describing: display))).suffix(64_000))
        transcript.scrollRangeToVisible(NSRange(location: transcript.string.utf16.count, length: 0))
    }
}
