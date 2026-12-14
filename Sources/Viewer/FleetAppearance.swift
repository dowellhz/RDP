import AppKit

extension NSColor {
    static let fleetBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.10, alpha: 1) : .white
    }

    static let fleetSelection = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.23, alpha: 1) : NSColor(white: 0.92, alpha: 1)
    }

    static let fleetPrimary = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.89, alpha: 1) : NSColor(white: 0.12, alpha: 1)
    }

    static let fleetPrimaryInk = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.10, alpha: 1) : .white
    }

    static let fleetSurface = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.14, alpha: 1) : NSColor(white: 0.97, alpha: 1)
    }

    static let fleetBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.24, alpha: 1) : NSColor(white: 0.89, alpha: 1)
    }
}

@MainActor
final class FleetRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let selection = bounds.insetBy(dx: 3, dy: 1)
        NSColor.fleetSelection.setFill()
        NSBezierPath(roundedRect: selection, xRadius: 8, yRadius: 8).fill()
        if isEmphasized || selectionHighlightStyle == .regular {
            let marker = NSRect(x: selection.minX + 5, y: selection.minY + 5, width: 4,
                                height: max(0, selection.height - 10))
            NSColor.fleetPrimary.setFill()
            NSBezierPath(roundedRect: marker, xRadius: 2, yRadius: 2).fill()
        }
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

@MainActor
final class FleetButton: NSButton {
    enum Kind { case primary, secondary, plain }

    private let kind: Kind
    private let compact: Bool

    init(_ title: String, kind: Kind, symbol: String?, compact: Bool = false, target: AnyObject?, action: Selector) {
        self.kind = kind
        self.compact = compact
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        setButtonType(.momentaryChange)
        let fontSize: CGFloat = compact ? 13 : 14
        font = .systemFont(ofSize: fontSize, weight: kind == .primary ? .semibold : .medium)
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            if compact { image?.isTemplate = true }
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        let tint: NSColor = kind == .primary ? .fleetPrimaryInk : .labelColor
        contentTintColor = tint
        setFleetTitle(title)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    func setFleetTitle(_ title: String) {
        self.title = title
        let fontSize: CGFloat = compact ? 13 : 14
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: kind == .primary ? NSColor.fleetPrimaryInk : NSColor.labelColor
        ])
    }

    override var intrinsicContentSize: NSSize {
        let original = super.intrinsicContentSize
        let additionalWidth: CGFloat = kind == .plain ? (compact ? 10 : 14) : (compact ? 18 : 22)
        return NSSize(width: max(compact ? 30 : 33, original.width + additionalWidth), height: compact ? 29 : 32)
    }

    override func draw(_ dirtyRect: NSRect) {
        if kind != .plain || isHighlighted {
            let color: NSColor = kind == .primary ? .fleetPrimary : .fleetSelection
            let opacity: CGFloat = !isEnabled ? 0.45 : isHighlighted ? 0.82 : 1
            color.withAlphaComponent(opacity).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        super.draw(dirtyRect)
    }
}

@MainActor
final class FleetFormPanel: NSObject {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                                backing: .buffered, defer: false)
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let content: NSStackView
    private let validate: () throws -> Void

    init(title: String, explanation: String, form: NSView, primary: String,
         firstResponder: NSView? = nil, validate: @escaping () throws -> Void) {
        self.validate = validate
        content = NSStackView()
        super.init()
        panel.title = title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = .fleetBackground
        panel.isReleasedWhenClosed = false
        panel.initialFirstResponder = firstResponder

        let width = max(350, form.fittingSize.width)
        let heading = NSTextField(wrappingLabelWithString: title)
        heading.font = .systemFont(ofSize: 23, weight: .semibold)
        let details = NSTextField(wrappingLabelWithString: explanation)
        details.font = .systemFont(ofSize: 13)
        details.textColor = .secondaryLabelColor
        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .secondaryLabelColor
        for field in [heading, details, errorLabel] {
            field.preferredMaxLayoutWidth = width
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        let cancel = FleetButton(localized("取消"), kind: .secondary, symbol: nil, target: self, action: #selector(cancelForm))
        cancel.keyEquivalent = "\u{1b}"
        let confirm = FleetButton(primary, kind: .primary, symbol: nil, target: self, action: #selector(confirmForm))
        confirm.keyEquivalent = "\r"
        for button in [cancel, confirm] { button.widthAnchor.constraint(greaterThanOrEqualToConstant: 84).isActive = true }
        let actions = NSStackView(views: [NSView(), cancel, confirm])
        actions.spacing = 8
        actions.widthAnchor.constraint(equalToConstant: width).isActive = true

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        for item in [heading, details, form, errorLabel, actions] { content.addArrangedSubview(item) }
        details.isHidden = explanation.isEmpty
        errorLabel.isHidden = true
        content.setCustomSpacing(18, after: details)
        content.setCustomSpacing(16, after: form)
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
    }

    func present(on window: NSWindow) async -> Bool {
        guard window.isVisible, window.attachedSheet == nil else { return false }
        return await withCheckedContinuation { continuation in
            window.beginSheet(panel) { result in continuation.resume(returning: result == .OK) }
        }
    }

    func runModal() -> Bool {
        panel.center()
        let result = NSApp.runModal(for: panel)
        panel.orderOut(nil)
        return result == .OK
    }

    @objc private func confirmForm() {
        panel.makeFirstResponder(nil)
        do {
            try validate()
            dismiss(.OK)
        } catch {
            errorLabel.stringValue = error.localizedDescription
            errorLabel.isHidden = false
            panel.setContentSize(content.fittingSize)
        }
    }

    @objc private func cancelForm() { dismiss(.cancel) }

    private func dismiss(_ response: NSApplication.ModalResponse) {
        if let parent = panel.sheetParent {
            parent.endSheet(panel, returnCode: response)
        } else {
            NSApp.stopModal(withCode: response)
        }
    }
}

@MainActor
func fleetEmptyState(symbol: String, text: String, overlaying parent: NSView) -> NSStackView {
    let symbolView = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
    symbolView.symbolConfiguration = .init(pointSize: 28, weight: .regular)
    symbolView.contentTintColor = .secondaryLabelColor
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: 14)
    label.textColor = .secondaryLabelColor
    let stack = NSStackView(views: [symbolView, label])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.centerXAnchor.constraint(equalTo: parent.centerXAnchor),
        stack.centerYAnchor.constraint(equalTo: parent.centerYAnchor, constant: -10)
    ])
    return stack
}
