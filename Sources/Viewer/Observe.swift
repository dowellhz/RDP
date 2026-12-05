import AppKit

@MainActor
final class ObserveGrid: NSObject, NSWindowDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
    private let targets: [(ManagedMac, DesktopLogin)]
    private let connect: (ManagedMac, DesktopLogin) -> Void
    private let finished: () -> Void
    private var tiles: [Int: (wire: Wire, display: RemoteDisplay, status: NSTextField)] = [:]

    init(targets: [(ManagedMac, DesktopLogin)], connect: @escaping (ManagedMac, DesktopLogin) -> Void, finished: @escaping () -> Void) {
        self.targets = targets
        self.connect = connect
        self.finished = finished
    }

    func start() {
        window.title = localized("观察 %1$@ 台设备", String(describing: targets.count))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior.insert(.fullScreenPrimary)
        let columns = min(4, Int(ceil(sqrt(Double(targets.count)))))
        let rows = stride(from: 0, to: targets.count, by: columns).map { start in
            let row = NSStackView()
            row.distribution = .fillEqually
            row.spacing = 10
            for i in start..<(start + columns) {
                row.addArrangedSubview(targets.indices.contains(i) ? makeTile(index: i) : NSView())
            }
            return row
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fillEqually
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = window.contentView!
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12)
        ])
        for row in rows { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        window.center()
        show()
    }

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func isViewing(_ host: String) -> Bool {
        tiles.keys.contains { remoteDeviceKey(targets[$0].0.host) == host }
    }

    var cliSessions: [CLISession] {
        tiles.map { index, tile in
            let mac = targets[index].0
            let frame = tile.display.frameImage
            let state = tile.status.toolTip != nil ? "disconnected" : frame == nil ? "connecting" : "connected"
            return CLISession(host: mac.host, mode: "observe_grid", state: state, observing: true,
                              title: mac.label, width: frame?.width, height: frame?.height)
        }
    }

    private func makeTile(index: Int) -> NSView {
        let (mac, login) = targets[index]
        let wire = Wire(host: mac.host, port: mac.vncPort)
        let name = NSTextField(labelWithString: mac.label)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let control = NSButton(title: localized("控制桌面"), target: self, action: #selector(openControl(_:)))
        control.tag = index
        let header = NSStackView(views: [name, NSView(), control])
        let photo = RemoteDisplay()
        let status = NSTextField(labelWithString: localized("正在连接…"))
        tiles[index] = (wire, photo, status)
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail
        let panel = NSStackView(views: [header, photo, status])
        panel.orientation = .vertical
        panel.alignment = .leading
        panel.spacing = 4
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: panel.widthAnchor),
            photo.widthAnchor.constraint(equalTo: panel.widthAnchor),
            status.widthAnchor.constraint(equalTo: panel.widthAnchor),
            photo.heightAnchor.constraint(greaterThanOrEqualToConstant: 58)
        ])

        wire.start()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { wire.cancel() }
        }
        Task { [weak self, weak photo, weak status] in
            defer { timeout.cancel(); wire.cancel() }
            do {
                try await RFBClient(wire: wire).run(password: login.password, username: login.username, windowHost: false) { _ in
                    guard self?.tiles[index]?.wire === wire else { return }
                    status?.stringValue = localized("已连接")
                } frame: { frame in
                    timeout.cancel()
                    guard self?.tiles[index]?.wire === wire else { return }
                    photo?.frameImage = frame
                }
            } catch {
                guard self?.tiles[index]?.wire === wire else { return }
                status?.stringValue = error.localizedDescription
                status?.toolTip = error.localizedDescription
            }
        }
        return panel
    }

    @objc private func openControl(_ sender: NSButton) {
        guard targets.indices.contains(sender.tag) else { return }
        let (mac, password) = targets[sender.tag]
        if let tile = tiles.removeValue(forKey: sender.tag) {
            tile.wire.cancel()
            tile.status.stringValue = localized("已移至独立窗口")
            tile.status.toolTip = nil
            tile.display.isHidden = true
        }
        if tiles.isEmpty { window.close() }
        connect(mac, password)
    }

    func windowWillClose(_ notification: Notification) {
        for tile in tiles.values { tile.wire.cancel() }
        tiles.removeAll()
        finished()
    }
}
