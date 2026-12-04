import AppKit

func remoteDeviceKey(_ host: String) -> String {
    host.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]."))).lowercased()
}

@MainActor
func openSystemScreenSharing(_ endpoint: DesktopEndpoint) async throws {
    var address = URLComponents()
    address.scheme = "vnc"
    let host = endpoint.host
    address.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    if endpoint.port != 5900 { address.port = Int(endpoint.port) }
    let workspace = NSWorkspace.shared
    guard let url = address.url,
          let app = workspace.urlForApplication(withBundleIdentifier: "com.apple.ScreenSharing") else {
        throw RemoteError(localized("系统屏幕共享无法打开该地址。"))
    }
    _ = try await workspace.open([url], withApplicationAt: app, configuration: .init())
}

@MainActor
final class Viewer: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private let connectionWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 490, height: 510),
                                            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let mode = NSSegmentedControl(labels: [localized("完整桌面"), localized("单窗口")], trackingMode: .selectOne, target: nil, action: nil)
    private let address = NSTextField(string: "")
    private let port = NSTextField(string: "5900")
    private let secret = NSSecureTextField(string: "")
    private let desktopLogin = DesktopLoginForm()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let action = FleetButton(localized("连接桌面"), kind: .primary, symbol: nil, target: nil, action: #selector(connect))
    private var pairingRow: NSStackView!
    private var listing: (host: String, wire: Wire)?
    private var pendingSSHWindows = Set<String>()
    private var sessions: [String: DisplaySession] = [:]
    private var observations: [UUID: ObserveGrid] = [:]
    private lazy var fleet = Fleet { [weak self] mac, secret, observe in
        self?.openDisplay(mac.host, mac.vncPort, secret, target: nil, observe: observe)
    } grid: { [weak self] targets in
        self?.observeGrid(targets)
    } quick: { [weak self] in
        self?.showConnection()
    } tunnelDesktop: { [weak self] mac, login, ssh in
        self?.openDisplay(mac.host, mac.vncPort, login, target: nil, makeTransport: {
            SSHTransport(mac: mac, port: mac.vncPort, login: ssh)
        })
    } tunnelWindow: { [weak self] mac, ssh in
        self?.openWindowViaSSH(mac, ssh: ssh)
    } focusConnection: { [weak self] host in
        self?.focusConnection(to: host) ?? false
    }
    private var editingWindowMode = false
    private var desktopValues = ("", "5900")
    private var windowValues = ("127.0.0.1", "5901")

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        connectionWindow.title = localized("快速连接")
        connectionWindow.backgroundColor = .fleetBackground
        connectionWindow.isReleasedWhenClosed = false

        let heading = NSTextField(labelWithString: localized("远程 Mac"))
        heading.font = .systemFont(ofSize: 28, weight: .semibold)
        mode.selectedSegment = 0
        mode.target = self
        mode.action = #selector(changeMode)
        address.placeholderString = localized("例如 mac-mini.local")
        address.delegate = self
        port.delegate = self
        secret.delegate = self
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 3
        status.font = .systemFont(ofSize: 12)

        let fields = NSGridView(views: [
            [NSTextField(labelWithString: localized("地址")), address],
            [NSTextField(labelWithString: localized("端口")), port]
        ])
        fields.columnSpacing = 14
        fields.rowSpacing = 10
        fields.column(at: 0).xPlacement = .trailing
        fields.column(at: 1).xPlacement = .fill
        address.widthAnchor.constraint(equalToConstant: 316).isActive = true

        action.target = self
        action.action = #selector(connect)
        action.keyEquivalent = "\r"
        pairingRow = NSStackView(views: [NSTextField(labelWithString: localized("配对码")), secret])
        pairingRow.spacing = 14
        secret.widthAnchor.constraint(equalToConstant: 280).isActive = true
        let stack = NSStackView(views: [heading, mode, fields, desktopLogin, pairingRow, status, action])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.setCustomSpacing(21, after: mode)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = connectionWindow.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 26),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 30),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -30),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        renderMode()
        connectionWindow.center()
        showFleet()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func installMenu() {
        let menu = NSMenu()
        let app = NSMenuItem()
        app.submenu = NSMenu()
        app.submenu?.addItem(withTitle: localized("退出 Remote Window"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(app)
        let file = NSMenuItem()
        file.submenu = NSMenu(title: localized("文件"))
        let new = file.submenu!.addItem(withTitle: localized("快速连接"), action: #selector(showConnection), keyEquivalent: "n")
        new.target = self
        let devices = file.submenu!.addItem(withTitle: localized("设备与任务"), action: #selector(showFleet), keyEquivalent: "1")
        devices.target = self
        file.submenu?.addItem(withTitle: localized("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(file)
        let edit = NSMenuItem()
        edit.submenu = NSMenu(title: localized("编辑"))
        edit.submenu?.addItem(withTitle: localized("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.submenu?.addItem(withTitle: localized("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.submenu?.addItem(withTitle: localized("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.submenu?.addItem(withTitle: localized("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(edit)
        let view = NSMenuItem()
        view.submenu = NSMenu(title: localized("显示"))
        let fullScreen = view.submenu!.addItem(withTitle: localized("切换全屏"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        menu.addItem(view)
        NSApp.mainMenu = menu
    }

    @objc private func showFleet() { fleet.show() }

    private func observeGrid(_ targets: [(ManagedMac, DesktopLogin)]) {
        var hosts = Set<String>()
        let targets = targets.filter { mac, _ in
            hosts.insert(remoteDeviceKey(mac.host)).inserted && !focusConnection(to: mac.host)
        }
        guard !targets.isEmpty else { return }
        if let (mac, login) = targets.first, targets.count == 1 {
            openDisplay(mac.host, mac.vncPort, login, target: nil, observe: true)
            return
        }
        let id = UUID()
        let observation = ObserveGrid(targets: targets) { [weak self] mac, password in
            self?.openDisplay(mac.host, mac.vncPort, password, target: nil)
        } finished: { [weak self] in
            self?.observations[id] = nil
        }
        observations[id] = observation
        observation.start()
    }

    private func focusConnection(to host: String) -> Bool {
        let key = remoteDeviceKey(host)
        if let session = sessions[key] {
            session.show()
            return true
        }
        if let observation = observations.values.first(where: { $0.isViewing(key) }) {
            observation.show()
            return true
        }
        if listing?.host == key {
            showConnection()
            return true
        }
        return pendingSSHWindows.contains(key)
    }

    @objc private func showConnection() { connectionWindow.makeKeyAndOrderFront(nil) }

    func controlTextDidChange(_ notification: Notification) {
        if editingWindowMode && listing != nil {
            listing?.wire.cancel()
            listing = nil
            renderMode()
        } else {
            updateLoginEndpoint()
        }
    }

    private func updateLoginEndpoint() {
        guard !editingWindowMode else { return }
        let host = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let number = UInt16(port.stringValue.trimmingCharacters(in: .whitespaces)), number > 0 else {
            desktopLogin.setEndpoint(nil)
            return
        }
        desktopLogin.setEndpoint(DesktopEndpoint(host: host, port: number), waitBeforeLoading: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showFleet() }
        return true
    }

    @objc private func changeMode() {
        let values = (address.stringValue, port.stringValue)
        if editingWindowMode { windowValues = values }
        else { desktopValues = values }
        editingWindowMode = mode.selectedSegment == 1
        let next = editingWindowMode ? windowValues : desktopValues
        (address.stringValue, port.stringValue) = next
        listing?.wire.cancel()
        listing = nil
        renderMode()
        updateLoginEndpoint()
    }

    private func renderMode() {
        desktopLogin.isHidden = editingWindowMode
        pairingRow.isHidden = !editingWindowMode
        action.setFleetTitle(editingWindowMode ? localized("选择远端窗口…") : localized("连接桌面"))
        action.isEnabled = true
        status.stringValue = editingWindowMode ? localized("通过 SSH 端口转发连接远端辅助程序，输入它显示的配对码。") :
            localized("在远端 Mac 开启屏幕共享，并允许要登录的账号访问。")
    }

    private func endpoint() -> (String, UInt16)? {
        let host = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let number = UInt16(port.stringValue.trimmingCharacters(in: .whitespaces)), number > 0 else {
            status.stringValue = localized("请输入有效的主机地址和端口（1–65535）。")
            return nil
        }
        return (host, number)
    }

    @objc private func connect() {
        guard let (host, port) = endpoint(), !focusConnection(to: host) else { return }
        if editingWindowMode {
            let token = secret.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                status.stringValue = localized("请输入远端辅助程序显示的配对码。")
                return
            }
            list(host, port, token)
        } else {
            updateLoginEndpoint()
            let login = desktopLogin.login
            do {
                try login.validate()
                openDisplay(host, port, login, target: nil)
            } catch {
                status.stringValue = error.localizedDescription
            }
        }
    }

    private func list(_ host: String, _ port: UInt16, _ token: String) {
        listing?.wire.cancel()
        let wire = Wire(host: host, port: port)
        listing = (remoteDeviceKey(host), wire)
        action.isEnabled = false
        status.stringValue = localized("正在获取窗口列表…")
        Task {
            do {
                let list = try await fetchWindowList(over: wire, token: token, timeoutSeconds: 10)
                guard listing?.wire === wire else { return }
                let selection = connectionWindow.isVisible ? chooseWindow(list, label: host) : nil
                guard listing?.wire === wire else { return }
                listing = nil
                renderMode()
                guard let selection else { return }
                openDisplay(host, port, DesktopLogin(password: token),
                            target: selection.window, observe: !list.control, video: selection.video)
            } catch {
                guard listing?.wire === wire else { return }
                listing = nil
                action.isEnabled = true
                status.stringValue = localized("获取窗口失败。%1$@", String(describing: error.localizedDescription))
            }
        }
    }

    private func openWindowViaSSH(_ mac: ManagedMac, ssh: SSHLogin) {
        let key = remoteDeviceKey(mac.host)
        guard !pendingSSHWindows.contains(key) else { return }
        if sessions[key] == nil && focusConnection(to: mac.host) { return }
        pendingSSHWindows.insert(key)
        Task {
            defer { pendingSSHWindows.remove(key) }
            do {
                let automatic = await RemoteAdmin.windowHostPairingCode(mac, login: ssh)
                let visible: String?
                if automatic == nil {
                    visible = await sessions[key]?.pairingCodeInFrame()
                } else {
                    visible = nil
                }
                let candidate = automatic ?? visible
                var pairing = try await pairedWindows(mac, ssh: ssh, candidate: candidate)
                if pairing == nil {
                    guard let code = await fleet.promptWindowPairing(mac) else { return }
                    pairing = try await pairedWindows(mac, ssh: ssh, candidate: code, allowManualFallback: false)
                }
                guard let (token, list) = pairing, let selection = chooseWindow(list, label: mac.label) else { return }
                sessions[key]?.close()
                pendingSSHWindows.remove(key)
                var activeSSH = ssh
                openDisplay(mac.host, 5901, DesktopLogin(password: token),
                            target: selection.window, observe: !list.control, video: selection.video,
                            renewSSH: { [weak self] in
                    guard let login = await self?.fleet.connectSSH(mac) else { return false }
                    activeSSH = login
                    return true
                }) {
                    SSHTransport(mac: mac, port: 5901, login: activeSSH)
                }
            } catch {
                let dialog = NSAlert()
                dialog.messageText = localized("无法获取远端窗口")
                dialog.informativeText = error.localizedDescription
                dialog.runModal()
            }
        }
    }

    private func pairedWindows(_ mac: ManagedMac, ssh: SSHLogin, candidate: String?,
                               allowManualFallback: Bool = true) async throws -> (String, WindowList)? {
        guard let candidate else { return nil }
        do {
            let wire = SSHTransport(mac: mac, port: 5901, login: ssh)
            return (candidate, try await fetchWindowList(over: wire, token: candidate, timeoutSeconds: 12))
        } catch let error as WindowHostRejection where allowManualFallback && error.message == hostPairingRejected {
            return nil
        }
    }

    private func fetchWindowList(over wire: any SessionTransport, token: String, timeoutSeconds: Int) async throws -> WindowList {
        try wire.start()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            if !Task.isCancelled { wire.cancel() }
        }
        defer { timeout.cancel(); wire.cancel() }
        try await wire.sendJSON(HostRequest(token: token))
        try await readHostStatus(wire)
        let list = try JSONDecoder().decode(WindowList.self, from: await wire.readMessage())
        guard !list.windows.isEmpty else { throw RemoteError(localized("远端没有可共享的应用窗口。")) }
        return list
    }

    private func chooseWindow(_ list: WindowList, label: String) -> (window: RemoteWindow, video: WindowVideoSettings)? {
        let choices = NSPopUpButton()
        for item in list.windows { choices.addItem(withTitle: String(item.id)) }
        for (index, item) in list.windows.enumerated() { choices.item(at: index)?.title = item.label }
        choices.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let videoForm = WindowVideoSettingsForm(supportsHighResolution: list.highResolutionAvailable == true)
        let supportsVideoSettings = list.videoSettingsAvailable == true
        let accessory = NSStackView(views: supportsVideoSettings ? [choices, videoForm] : [choices])
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 12
        var selection: (RemoteWindow, WindowVideoSettings)?
        let dialog = FleetFormPanel(title: localized("选择远端窗口"),
            explanation: list.control ? label : localized("%1$@ 尚未授予辅助功能权限。当前可以查看画面。", String(describing: label)),
            form: accessory, primary: localized("打开"), firstResponder: choices) {
            let index = choices.indexOfSelectedItem
            guard list.windows.indices.contains(index) else { throw RemoteError(localized("请选择一个远端窗口。")) }
            let video = try supportsVideoSettings ? videoForm.settings() : WindowVideoSettings()
            selection = (list.windows[index], video)
        }
        return dialog.runModal() ? selection : nil
    }

    private func openDisplay(_ host: String, _ port: UInt16, _ login: DesktopLogin, target: RemoteWindow?, observe: Bool = false, video: WindowVideoSettings = WindowVideoSettings(),
                             renewSSH: (() async -> Bool)? = nil,
                             makeTransport: (() -> any SessionTransport)? = nil) {
        guard !focusConnection(to: host) else { return }
        let key = remoteDeviceKey(host)
        let session = DisplaySession(host: host, port: port, login: login, target: target, observe: observe, video: video,
                                     renewSSH: renewSSH, makeTransport: makeTransport) { [weak self] in
            self?.sessions[key] = nil
        }
        sessions[key] = session
        session.start()
    }
}

private struct WindowHostRejection: LocalizedError {
    let message: String
    var errorDescription: String? { localized(message) }
}

private func readHostStatus(_ wire: any RFBTransport) async throws {
    if try await wire.byte() != 0 {
        throw WindowHostRejection(message: String(decoding: try await wire.readMessage(), as: UTF8.self))
    }
}

@MainActor
private final class DisplaySession: NSObject, NSWindowDelegate {
    private let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
    private let display: RemoteDisplay
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var titlebarContent: NSView?
    private var wire: any SessionTransport
    private let makeTransport: () -> any SessionTransport
    private let renewSSH: (() async -> Bool)?
    private let target: RemoteWindow?
    private let login: DesktopLogin
    private let video: WindowVideoSettings
    private let host: String
    private let desktopEndpoint: DesktopEndpoint?
    private let onClose: () -> Void
    private var observing: Bool
    private var inputReady = false
    private var clipboard: String?
    private var windowClipboard = false
    private var chatAvailable = false
    private var chat: SessionChat?
    private var controlButton: NSButton?
    private var sendClipboardButton: NSButton?
    private var receiveClipboardButton: NSButton?
    private var chatButton: NSButton?
    private var fullscreenButton: NSButton?
    private var resolutionButton: NSButton?
    private var toolbarFeedback: (popover: NSPopover, heading: NSTextField, message: NSTextField, pairingAction: NSButton)?
    private weak var feedbackButton: NSButton?
    private var clipboardRequestTimeout: Task<Void, Never>?
    private var pairingRecognition: Task<Void, Never>?
    private var shortcutButtons: [NSButton] = []
    private var desktopLayout: RFBDesktopLayout?
    private var resizeFailure: String?
    private var dynamicResolution = false
    private var resizeTask: Task<Void, Never>?
    private var resizeTimeout: Task<Void, Never>?
    private var requestedSize: CGSize?
    private var appsShortcut: Task<Void, Never>?
    private var receivedFrame = false
    private var closed = false
    private var connectionID = UUID()
    private var connectionTask: Task<Void, Never>?
    private var windowRecovery: Task<Void, Never>?
    private var windowRecoveryAttempt = 0
    private static let windowRecoveryDelays = [1, 2, 4, 8, 15, 15]
    private var connectionMode: VNCConnectionMode = .standard
    private var modeButton: NSButton?
    private var streamingUpdates = false
    private var continuousConfirmed = false
    private var cursorReceived = false
    private var statistics: RFBStatistics?
    private var infoRefresh: Task<Void, Never>?
    private var awaitingFrame = true
    private var offeredCredentialSave = false

    init(host: String, port: UInt16, login: DesktopLogin, target: RemoteWindow?, observe: Bool, video: WindowVideoSettings,
         renewSSH: (() async -> Bool)? = nil, makeTransport: (() -> any SessionTransport)?, onClose: @escaping () -> Void) {
        let factory = makeTransport ?? { Wire(host: host, port: port, keepAlive: target != nil) }
        self.makeTransport = factory
        self.renewSSH = renewSSH
        wire = factory()
        self.target = target
        display = target == nil ? RemoteDisplay() : WindowTextDisplay()
        self.login = login
        self.video = video
        self.host = host
        desktopEndpoint = target == nil ? DesktopEndpoint(host: host, port: port) : nil
        self.onClose = onClose
        observing = observe
        super.init()
    }

    func start() {
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.minSize = target == nil ? NSSize(width: 575, height: 250) : NSSize(width: 415, height: 165)
        setWindowTitle(target?.label ?? host)
        window.collectionBehavior.insert(.fullScreenPrimary)
        setUpDisplay()
        window.acceptsMouseMovedEvents = true
        window.center()
        show()
        window.makeFirstResponder(display)
        connect()
    }

    private func connect() {
        connectionID = UUID()
        let id = connectionID
        let wire = self.wire
        let statistics = target == nil ? RFBStatistics() : nil
        self.statistics = statistics
        continuousConfirmed = false
        cursorReceived = false
        resizeFailure = nil
        display.setPointerShape(nil)
        display.onFrameDrawn = { [weak self, weak statistics] in
            if self?.connectionID == id && self?.inputReady == true { statistics?.recordDraw() }
        }
        let cursorHandler: (@MainActor (RFBPointerShape) -> Void)?
        if target == nil {
            cursorHandler = { [weak self] shape in
                guard let self, connectionID == id, !closed else { return }
                cursorReceived = true
                display.setPointerShape(shape)
            }
        } else {
            cursorHandler = nil
        }
        do { try wire.start() }
        catch { connectionFailed(error); return }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { wire.cancel() }
        }
        connectionTask = Task { [weak self, target, login, video, connectionMode] in
            defer { timeout.cancel(); wire.cancel() }
            do {
                if let target {
                    try await wire.sendJSON(HostRequest(token: login.password, window: target.id, video: video, ownerPID: target.ownerPID))
                    try await readHostStatus(wire)
                }
                try await RFBClient(wire: wire, statistics: statistics).run(password: target == nil ? login.password : "", username: login.username,
                    windowHost: target != nil, preferVideo: video.useH264, windowQuality: video.quality,
                    mode: connectionMode, clipboard: { [weak self] text in
                    guard let self, connectionID == id, !closed else { return }
                    didReceiveClipboard(text)
                }, windowClipboardAvailable: { [weak self] in
                    guard let self, connectionID == id, !closed else { return }
                    windowClipboard = true
                    updateInput()
                }, chatAvailable: { [weak self] in
                    guard let self, connectionID == id, !closed else { return }
                    chatAvailable = true
                    updateInput()
                }, chatMessage: { [weak self] text in
                    guard let self, connectionID == id, !closed else { return }
                    sessionChat().received(text)
                }, windowCodec: { [weak self] codec in
                    guard let self, connectionID == id, !closed else { return }
                    setWindowSubtitle(codec)
                }, desktopLayout: { [weak self] layout in
                    guard let self, connectionID == id, !closed else { return }
                    updateDesktopLayout(layout)
                }, continuousUpdates: { [weak self] streaming in
                    guard let self, connectionID == id, !closed else { return }
                    streamingUpdates = streaming
                    continuousConfirmed = true
                    refreshConnectionMode()
                }, pointerShape: cursorHandler) { [weak self] name in
                    guard let self, connectionID == id, !closed else { return }
                    connected(name)
                } frame: { [weak self] frame in
                    timeout.cancel()
                    guard let self, connectionID == id, !closed else { return }
                    show(frame)
                }
            } catch {
                guard let self, connectionID == id, !closed, !Task.isCancelled else { return }
                connectionFailed(error)
            }
        }
    }

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window.close() }

    func pairingCodeInFrame() async -> String? {
        guard let image = display.frameImage?.image else { return nil }
        return try? await Task.detached(priority: .userInitiated) { try VisiblePairingCode.read(from: image) }.value
    }

    private func setUpDisplay() {
        window.contentView = display
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let control = toolbarButton(localized("控制／仅观察"), symbol: "cursorarrow", action: #selector(switchControl))
        controlButton = control
        let send = toolbarButton(localized("发送剪贴板"), symbol: "square.and.arrow.up", action: #selector(sendClipboard))
        sendClipboardButton = send
        let receive = toolbarButton(localized("取回剪贴板"), symbol: "square.and.arrow.down", action: #selector(receiveClipboard))
        receiveClipboardButton = receive
        let fullscreen = toolbarButton(localized("全屏"), symbol: "viewfinder", action: #selector(toggleFullscreen))
        fullscreenButton = fullscreen
        let toolbar = NSStackView(views: [control])
        if target == nil {
            let resolution = toolbarButton(localized("动态分辨率"), symbol: "arrow.up.left.and.arrow.down.right", action: #selector(toggleResolution))
            let modes = toolbarButton(localized("连接模式"), symbol: "speedometer", action: #selector(showConnectionModes(_:)))
            let apps = toolbarButton(localized("远端应用列表"), symbol: "square.grid.2x2", action: #selector(showRemoteApps))
            let mission = toolbarButton(localized("远端调度中心"), symbol: "rectangle.3.group", action: #selector(showMissionControl))
            let desktop = toolbarButton(localized("显示远端桌面"), symbol: "macwindow", action: #selector(showRemoteDesktop))
            let info = toolbarButton(localized("连接详情"), symbol: "info.circle", action: #selector(showConnectionInfo(_:)))
            resolutionButton = resolution
            modeButton = modes
            shortcutButtons = [apps, mission, desktop]
            for button in [resolution, modes, apps, mission, desktop] { toolbar.addArrangedSubview(button) }
            toolbar.setCustomSpacing(12, after: modes)
            toolbar.setCustomSpacing(12, after: desktop)
            toolbar.addArrangedSubview(info)
        }
        toolbar.addArrangedSubview(send)
        toolbar.addArrangedSubview(receive)
        if target != nil {
            let chat = toolbarButton(localized("聊天"), symbol: "bubble.left.and.bubble.right", action: #selector(openChat))
            chatButton = chat
            toolbar.addArrangedSubview(chat)
            toolbar.addArrangedSubview(toolbarButton(localized("输入法"), symbol: "keyboard", action: #selector(showInputMethod(_:))))
        }
        toolbar.addArrangedSubview(toolbarButton(localized("本地缩放"), symbol: "plus.magnifyingglass", action: #selector(showZoomMenu(_:))))
        toolbar.addArrangedSubview(fullscreen)
        toolbar.alignment = .centerY
        toolbar.spacing = 3
        toolbar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        installTitlebar(accessory, toolbar: toolbar)
        updateInput()
    }

    private func installTitlebar(_ accessory: NSTitlebarAccessoryViewController, toolbar: NSStackView) {
        window.titleVisibility = .hidden
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        subtitleLabel.font = .systemFont(ofSize: 10)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.isHidden = true
        for label in [titleLabel, subtitleLabel] {
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let titles = NSStackView(views: [titleLabel, subtitleLabel])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 0
        titles.translatesAutoresizingMaskIntoConstraints = false
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        let toolbarSize = toolbar.fittingSize
        let content = NSView(frame: CGRect(x: 0, y: 0, width: titlebarWidth, height: toolbarSize.height))
        content.addSubview(titles)
        content.addSubview(toolbar)
        NSLayoutConstraint.activate([
            titles.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: toolbar.leadingAnchor, constant: -12),
            titles.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            toolbar.widthAnchor.constraint(equalToConstant: toolbarSize.width),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            toolbar.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        titlebarContent = content
        accessory.automaticallyAdjustsSize = false
        accessory.view = content
        window.addTitlebarAccessoryViewController(accessory)
        resizeTitlebar()
    }

    private var titlebarWidth: CGFloat {
        // Leave space for the standard window buttons and a gap after them.
        max(0, window.frame.width - 88)
    }

    private func resizeTitlebar() {
        guard let titlebarContent else { return }
        titlebarContent.setFrameSize(NSSize(width: titlebarWidth, height: titlebarContent.frame.height))
    }

    private func setWindowTitle(_ title: String) {
        window.title = title
        titleLabel.stringValue = title
        titleLabel.toolTip = title
    }

    private func setWindowSubtitle(_ subtitle: String) {
        subtitleLabel.stringValue = subtitle
        subtitleLabel.toolTip = subtitle
        subtitleLabel.isHidden = subtitle.isEmpty
    }

    private func toolbarButton(_ title: String, symbol: String, action: Selector) -> NSButton {
        let button = FleetButton("", kind: .plain, symbol: symbol, target: self, action: action)
        button.setAccessibilityLabel(title)
        button.toolTip = title
        return button
    }

    @objc private func showInputMethod(_ sender: NSButton) {
        guard let textDisplay = display as? WindowTextDisplay else { return }
        let menu = NSMenu()
        let context = textDisplay.inputContext
        for source in context?.keyboardInputSources ?? [] {
            let title = NSTextInputContext.localizedName(forInputSource: source) ?? source
            let item = menu.addItem(withTitle: title, action: #selector(selectInputMethod(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = source
            item.state = textDisplay.usesLocalInput && context?.selectedKeyboardInputSource == source ? .on : .off
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        let local = menu.addItem(withTitle: localized("使用本机输入法"), action: #selector(selectInputMethod(_:)), keyEquivalent: "")
        local.target = self
        local.state = textDisplay.usesLocalInput ? .on : .off
        let raw = menu.addItem(withTitle: localized("直接发送按键"), action: #selector(selectInputMethod(_:)), keyEquivalent: "")
        raw.target = self
        raw.tag = 1
        raw.state = textDisplay.usesLocalInput ? .off : .on
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 3), in: sender)
    }

    @objc private func selectInputMethod(_ sender: NSMenuItem) {
        guard let textDisplay = display as? WindowTextDisplay else { return }
        window.makeFirstResponder(textDisplay)
        textDisplay.usesLocalInput = sender.tag != 1
        if let source = sender.representedObject as? String {
            textDisplay.inputContext?.selectedKeyboardInputSource = source
        }
    }

    @objc private func showZoomMenu(_ sender: NSButton) {
        let menu = NSMenu()
        for zoom in RemoteDisplayZoom.allCases {
            let item = menu.addItem(withTitle: zoom.title, action: #selector(changeZoom(_:)), keyEquivalent: "")
            item.target = self
            item.tag = zoom.rawValue
            item.state = zoom == display.zoom ? .on : .off
            if zoom != .fit { item.toolTip = localized("按住 Option 拖动画面，可查看超出窗口的区域") }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 3), in: sender)
    }

    @objc private func changeZoom(_ sender: NSMenuItem) {
        guard let zoom = RemoteDisplayZoom(rawValue: sender.tag) else { return }
        display.zoom = zoom
        window.makeFirstResponder(display)
    }

    @objc private func showConnectionInfo(_ sender: NSButton) {
        if isShowingFeedback(from: sender) {
            toolbarFeedback?.popover.close()
            return
        }
        guard let statistics else { return }
        infoRefresh?.cancel()
        let first = statistics.sample()
        showToolbarFeedback(localized("连接详情"), connectionInfo(first, sampling: true), from: sender)
        infoRefresh = Task { [weak self, weak sender] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let sender, self.statistics === statistics,
                      isShowingFeedback(from: sender) else { return }
                showToolbarFeedback(localized("连接详情"), connectionInfo(statistics.sample()), from: sender)
            }
        }
    }

    private func connectionInfo(_ sample: RFBStatistics.Sample, sampling: Bool = false) -> String {
        let size = display.frameImage.map { "\($0.width) × \($0.height)" } ?? localized("等待画面")
        let encodings = sample.encodings.isEmpty ? localized("等待首帧") : sample.encodings
        let processing = sample.processingMilliseconds.map { String(format: "%.1f ms", $0) } ?? "—"
        let bandwidth = sample.bitsPerSecond >= 1_000_000
            ? String(format: "%.2f Mb/s", sample.bitsPerSecond / 1_000_000)
            : String(format: "%.0f kb/s", sample.bitsPerSecond / 1_000)
        let frameRates = String(format: localized("%.1f / %.1f 帧/秒"), sample.updateRate, sample.drawRate)
        let rates = sampling ? localized("正在采样…") :
            localized("接收流量　%1$@\n更新 / 绘制　%2$@\n平均更新处理　%3$@", bandwidth, frameRates, processing)
        let stream = streamingUpdates ? localized("已启用") : continuousConfirmed ? localized("已停止，回到逐帧请求")
            : connectionMode == .lowLatency ? localized("已请求，尚未收到确认") : localized("标准模式，未请求")
        let resolution = resizeFailure ?? (desktopLayout?.supportsSingleScreenResize == true
            ? (dynamicResolution ? localized("已开启") : localized("已收到单屏布局")) : desktopLayout == nil ? localized("尚未收到布局") : localized("当前布局不提供单屏调整"))
        let cursor = cursorReceived ? localized("已收到光标形状") : localized("已请求，尚未收到形状")
        return localized("画面　%1$@\n收到的编码　%2$@\n%3$@\n\n连续更新　%4$@\n动态分辨率　%5$@\n远端光标　%6$@\n剪贴板　基础 VNC 文本",
                         size, encodings, rates, stream, resolution, cursor)
    }

    private func sessionChat() -> SessionChat {
        if let chat { return chat }
        let conversation = SessionChat(peer: host) { [wire] in wire.sendInput($0) }
        chat = conversation
        return conversation
    }

    @objc private func openChat() { sessionChat().show() }
    @objc private func toggleFullscreen() { window.toggleFullScreen(nil) }

    func windowDidEnterFullScreen(_ notification: Notification) { updateFullscreenButton() }
    func windowDidExitFullScreen(_ notification: Notification) { updateFullscreenButton() }

    private func updateFullscreenButton() {
        let fullscreen = window.styleMask.contains(.fullScreen)
        let title = fullscreen ? localized("退出全屏") : localized("全屏")
        fullscreenButton?.setAccessibilityLabel(title)
        fullscreenButton?.toolTip = title
        fullscreenButton?.image = NSImage(systemSymbolName: fullscreen ? "arrow.down.right.and.arrow.up.left" : "viewfinder",
                                          accessibilityDescription: nil)
    }

    @objc private func showConnectionModes(_ sender: NSButton) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for mode in VNCConnectionMode.allCases {
            let item = menu.addItem(withTitle: mode.title, action: #selector(changeConnectionMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            item.state = connectionMode == mode ? .on : .off
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: localized("HDR · 当前 VNC 不可用"), action: nil, keyEquivalent: "").isEnabled = false
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 3), in: sender)
    }

    @objc private func changeConnectionMode(_ sender: NSMenuItem) {
        guard let mode = VNCConnectionMode(rawValue: sender.tag), mode != connectionMode, inputReady else { return }
        display.releaseInput()
        cancelAppsShortcut()
        stopDynamicResolution()
        inputReady = false
        desktopLayout = nil
        clipboard = nil
        finishClipboardRequest()
        pairingRecognition?.cancel()
        pairingRecognition = nil
        toolbarFeedback?.popover.close()
        infoRefresh?.cancel()
        connectionMode = mode
        streamingUpdates = false
        awaitingFrame = true
        updateInput()
        setWindowSubtitle(localized("正在重连 · %1$@", String(describing: mode.title)))
        connectionTask?.cancel()
        wire.cancel()
        wire = makeTransport()
        connect()
    }

    private func refreshConnectionMode() {
        let status = streamingUpdates ? localized("连续更新已启用") : localized("逐帧请求")
        modeButton?.toolTip = localized("连接模式 · %1$@ · %2$@", String(describing: connectionMode.title), String(describing: status))
        if !awaitingFrame {
            setWindowSubtitle(connectionMode == .lowLatency ? (streamingUpdates ? localized("低延迟 · 连续更新") : localized("低延迟 · 远端使用逐帧请求")) : "")
        }
    }

    @objc private func toggleResolution() {
        guard inputReady else { return }
        if dynamicResolution {
            stopDynamicResolution()
            updateInput()
            setWindowSubtitle("")
            showResolutionFeedback(localized("已关闭。窗口缩放会继续在本地适配画面。"))
        } else if observing {
            showResolutionFeedback(localized("当前为仅观察模式。启用控制后可调整远端分辨率。"))
        } else if desktopLayout?.supportsSingleScreenResize == true {
            dynamicResolution = true
            resizeFailure = nil
            updateInput()
            setWindowSubtitle("")
            showResolutionFeedback(localized("已开启。拖动窗口边缘时，会请求远端调整分辨率。"))
            scheduleDesktopResize()
        } else {
            showResolutionFeedback(localized("远端未提供分辨率调整。拖动窗口边缘仍可在本地缩放画面。"))
        }
    }

    private func showResolutionFeedback(_ text: String) {
        showToolbarFeedback(localized("动态分辨率"), text, from: resolutionButton)
    }

    private func showToolbarFeedback(_ title: String, _ text: String, from button: NSButton?, offerVisiblePairing: Bool = false) {
        guard let button, button.window != nil else { return }
        let feedback = toolbarFeedback ?? makeToolbarFeedback()
        toolbarFeedback = feedback
        if feedbackButton !== button { feedback.popover.close() }
        feedbackButton = button
        feedback.heading.stringValue = title
        feedback.message.stringValue = text
        feedback.pairingAction.isHidden = !offerVisiblePairing
        if let content = feedback.popover.contentViewController?.view {
            feedback.popover.contentSize = content.fittingSize
        }
        if !feedback.popover.isShown {
            feedback.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func makeToolbarFeedback() -> (popover: NSPopover, heading: NSTextField, message: NSTextField, pairingAction: NSButton) {
        let heading = NSTextField(labelWithString: "")
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let message = NSTextField(wrappingLabelWithString: "")
        message.textColor = .secondaryLabelColor
        message.widthAnchor.constraint(equalToConstant: 215).isActive = true
        message.preferredMaxLayoutWidth = 215
        let pairing = FleetButton(localized("从画面复制配对码"), kind: .secondary, symbol: "doc.on.doc",
                                 target: self, action: #selector(copyVisiblePairingCode))
        pairing.isHidden = true
        let content = NSStackView(views: [heading, message, pairing])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        let controller = NSViewController()
        controller.view = content
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        return (popover, heading, message, pairing)
    }

    private func isShowingFeedback(from button: NSButton?) -> Bool {
        button != nil && feedbackButton === button && toolbarFeedback?.popover.isShown == true
    }

    private func reportResolutionFailure(_ message: String) {
        resizeFailure = message
        stopDynamicResolution()
        updateInput()
        setWindowSubtitle(message)
        if isShowingFeedback(from: resolutionButton) || (window.isKeyWindow && toolbarFeedback?.popover.isShown != true) {
            showResolutionFeedback(message + localized("。已关闭动态分辨率，可继续在本地缩放画面。"))
        }
    }

    private func updateDesktopLayout(_ layout: RFBDesktopLayout) {
        guard !closed else { return }
        if layout.reason == 1 && layout.status != 0 {
            if layout.status != 4 && requestedSize != nil {
                reportResolutionFailure(localized("远端拒绝调整分辨率"))
            }
            return
        }
        desktopLayout = layout
        guard layout.supportsSingleScreenResize else {
            if dynamicResolution { reportResolutionFailure(localized("远端已停止提供分辨率调整")) }
            return
        }
        let size = CGSize(width: Int(layout.width), height: Int(layout.height))
        if layout.reason == 1 || requestedSize == size {
            if dynamicResolution && requestedSize != nil && isShowingFeedback(from: resolutionButton) {
                showResolutionFeedback(localized("已开启。远端分辨率已设为 %1$@ × %2$@。", String(describing: layout.width), String(describing: layout.height)))
            }
            resizeTimeout?.cancel()
            requestedSize = nil
        }
        scheduleDesktopResize()
    }

    private func scheduleDesktopResize() {
        guard dynamicResolution, requestedSize == nil else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.requestDesktopResize()
        }
    }

    private func requestDesktopResize() {
        guard dynamicResolution, requestedSize == nil, let desktopLayout, desktopLayout.supportsSingleScreenResize else { return }
        let available = display.convertToBacking(display.bounds).size
        guard available.width > 0, available.height > 0 else { return }
        let scale = min(1, 3840 / available.width, 2160 / available.height)
        let width = UInt16(max(320, (available.width * scale).rounded(.down)))
        let height = UInt16(max(200, (available.height * scale).rounded(.down)))
        guard width != desktopLayout.width || height != desktopLayout.height else { return }
        requestedSize = CGSize(width: Int(width), height: Int(height))
        setWindowSubtitle("")
        wire.sendInput(desktopLayout.resizeMessage(width: width, height: height))
        resizeTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, !Task.isCancelled else { return }
            reportResolutionFailure(localized("远端未确认分辨率"))
        }
    }

    private func stopDynamicResolution() {
        dynamicResolution = false
        resizeTask?.cancel()
        resizeTimeout?.cancel()
        requestedSize = nil
    }

    func windowDidResize(_ notification: Notification) {
        resizeTitlebar()
        display.refreshViewport()
        scheduleDesktopResize()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        display.refreshViewport()
        scheduleDesktopResize()
    }

    @objc private func showRemoteApps() {
        guard appsShortcut == nil, sendShortcut(0x20, modifier: 0xffe7) else { return }
        appsShortcut = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            _ = sendShortcut(0x31, modifier: 0xffe7)
            appsShortcut = nil
        }
    }

    @objc private func showMissionControl() { _ = sendShortcut(0xff52, modifier: 0xffe3) }
    @objc private func showRemoteDesktop() { _ = sendShortcut(0xffc8) }

    @discardableResult
    private func sendShortcut(_ key: UInt32, modifier: UInt32? = nil) -> Bool {
        guard inputReady, !observing, !closed else { return false }
        display.releaseInput()
        var message = Data()
        if let modifier { message.append(keyMessage(modifier, down: true)) }
        message.append(keyMessage(key, down: true))
        message.append(keyMessage(key, down: false))
        if let modifier { message.append(keyMessage(modifier, down: false)) }
        wire.sendInput(message)
        window.makeFirstResponder(display)
        return true
    }

    @objc private func switchControl() {
        display.releaseInput()
        observing.toggle()
        if observing {
            stopDynamicResolution()
            cancelAppsShortcut()
        }
        updateInput()
        window.makeFirstResponder(display)
    }

    @objc private func sendClipboard() {
        let title = localized("发送剪贴板")
        guard !observing else {
            showToolbarFeedback(title, localized("请先启用控制，再向远端发送文字。"), from: sendClipboardButton)
            return
        }
        guard target == nil || windowClipboard else {
            showToolbarFeedback(title, localized("远端未提供剪贴板共享。"), from: sendClipboardButton)
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            showToolbarFeedback(title, localized("本机剪贴板里没有文字。先复制一段文字再试。"), from: sendClipboardButton)
            return
        }
        let utf8 = target != nil
        guard let bytes = text.data(using: utf8 ? .utf8 : .isoLatin1) else {
            showToolbarFeedback(title, localized("当前 VNC 连接只支持 Latin-1 文本，无法发送中文等字符。"), from: sendClipboardButton)
            return
        }
        guard bytes.count <= 1_048_576 else {
            showToolbarFeedback(title, localized("文字超过 1 MB，请复制较短的内容再试。"), from: sendClipboardButton)
            return
        }
        var message = utf8 ? Data([windowClipboardMessage, 1]) : Data([6, 0, 0, 0])
        message.put(UInt32(bytes.count))
        message.append(bytes)
        showToolbarFeedback(title, localized("正在发送本机剪贴板文字…"), from: sendClipboardButton)
        let id = connectionID
        Task { [weak self, wire, message] in
            let status: String
            do {
                try await wire.send(message)
                status = localized("文字已发出，可以在远端尝试粘贴。")
            } catch {
                status = localized("发送失败。请检查连接后重试。")
            }
            guard let self, connectionID == id, !closed, isShowingFeedback(from: sendClipboardButton) else { return }
            showToolbarFeedback(title, status, from: sendClipboardButton)
        }
    }

    @objc private func receiveClipboard() {
        if target != nil {
            guard windowClipboard else {
                showToolbarFeedback(localized("取回剪贴板"), localized("远端未提供剪贴板共享。"), from: receiveClipboardButton)
                return
            }
            showToolbarFeedback(localized("取回剪贴板"), localized("正在读取远端剪贴板…"), from: receiveClipboardButton)
            guard clipboardRequestTimeout == nil else { return }
            wire.sendInput(Data([windowClipboardMessage, 0]))
            clipboardRequestTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                finishClipboardRequest()
                if isShowingFeedback(from: receiveClipboardButton) {
                    showToolbarFeedback(localized("取回剪贴板"), localized("远端尚未回应。可以再试一次。"), from: receiveClipboardButton)
                }
            }
        } else if let clipboard, !clipboard.isEmpty {
            let copied = copyToLocalClipboard(clipboard)
            showToolbarFeedback(localized("取回剪贴板"), clipboardCopyStatus(copied), from: receiveClipboardButton,
                                offerVisiblePairing: display.frameImage != nil)
        } else {
            showToolbarFeedback(localized("取回剪贴板"), localized("尚未收到远端剪贴板。如果 Host 窗口已显示配对码，可以从画面复制。"),
                                from: receiveClipboardButton, offerVisiblePairing: display.frameImage != nil)
        }
    }

    @objc private func copyVisiblePairingCode() {
        guard pairingRecognition == nil, let image = display.frameImage?.image else { return }
        let id = connectionID
        showToolbarFeedback(localized("取回剪贴板"), localized("正在识别 Host 窗口里的配对码…"), from: receiveClipboardButton)
        pairingRecognition = Task { [weak self] in
            let recognition = Task.detached(priority: .userInitiated) { try VisiblePairingCode.read(from: image) }
            let result = await recognition.result
            guard let self, connectionID == id, !closed, !Task.isCancelled else { return }
            pairingRecognition = nil
            let message: String
            switch result {
            case .success(let code?):
                message = copyToLocalClipboard(code) ? localized("配对码已复制。可在「打开远端窗口」里粘贴。") : localized("无法写入本机剪贴板，请重试。")
            case .success(nil):
                message = localized("未找到唯一的配对码。请把 Host 窗口完整显示在远端桌面上，再试一次。")
            case .failure:
                message = localized("识别失败。请确认 Host 窗口清晰可见，再试一次。")
            }
            if isShowingFeedback(from: receiveClipboardButton) {
                showToolbarFeedback(localized("取回剪贴板"), message, from: receiveClipboardButton, offerVisiblePairing: true)
            }
        }
    }

    private func didReceiveClipboard(_ text: String) {
        clipboard = text
        if target != nil {
            let copied = !text.isEmpty && copyToLocalClipboard(text)
            if clipboardRequestTimeout != nil && isShowingFeedback(from: receiveClipboardButton) {
                let status = text.isEmpty ? localized("远端没有返回可复制的文字。") : clipboardCopyStatus(copied)
                showToolbarFeedback(localized("取回剪贴板"), status, from: receiveClipboardButton)
            }
            finishClipboardRequest()
        }
        updateInput()
    }

    private func finishClipboardRequest() {
        clipboardRequestTimeout?.cancel()
        clipboardRequestTimeout = nil
    }

    private func clipboardCopyStatus(_ copied: Bool) -> String {
        copied ? localized("远端文字已复制到本机，可以直接粘贴。") : localized("无法写入本机剪贴板，请重试。")
    }

    private func copyToLocalClipboard(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    private func updateInput() {
        let ready = inputReady && !awaitingFrame
        let controlTitle = observing ? localized("仅观察 · 点击启用控制") : localized("正在控制 · 点击仅观察")
        controlButton?.image = NSImage(systemSymbolName: observing ? "eye" : "cursorarrow", accessibilityDescription: nil)
        controlButton?.toolTip = controlTitle
        controlButton?.setAccessibilityLabel(controlTitle)
        controlButton?.isEnabled = ready
        sendClipboardButton?.isEnabled = ready
        receiveClipboardButton?.isEnabled = ready
        chatButton?.isEnabled = ready && chatAvailable
        for button in shortcutButtons { button.isEnabled = ready && !observing }
        resolutionButton?.isEnabled = ready
        modeButton?.isEnabled = ready
        let resolutionTitle = dynamicResolution ? localized("动态分辨率已开启") : localized("动态分辨率")
        resolutionButton?.toolTip = resolutionTitle
        resolutionButton?.setAccessibilityLabel(resolutionTitle)
        resolutionButton?.contentTintColor = dynamicResolution ? .controlAccentColor : .labelColor
        display.send = ready && !observing ? { [wire] data in wire.sendInput(data) } : nil
    }

    private func connected(_ name: String) {
        guard !closed else { return }
        if target == nil && !name.isEmpty { setWindowTitle(name) }
        inputReady = true
        updateInput()
        guard let desktopEndpoint, login.remember, !offeredCredentialSave else { return }
        offeredCredentialSave = true
        Task { [weak self, login] in
            do {
                try await DesktopCredentials.shared.save(login, for: desktopEndpoint)
            } catch {
                guard let self, !closed, window.attachedSheet == nil else { return }
                let alert = NSAlert()
                alert.messageText = localized("已连接，但无法保存登录资料")
                alert.informativeText = error.localizedDescription
                await alert.beginSheetModal(for: window)
            }
        }
    }

    private func show(_ frame: DesktopFrame) {
        if awaitingFrame {
            awaitingFrame = false
            windowRecoveryAttempt = 0
            updateInput()
            if target == nil { refreshConnectionMode() }
        }
        let previous = display.frameImage
        if previous?.width != frame.width || previous?.height != frame.height {
            let size = CGSize(width: frame.width, height: frame.height)
            if !receivedFrame, let screen = window.screen {
                let available = screen.visibleFrame.size
                let scale = min(1, (available.width - 80) / size.width, (available.height - 100) / size.height)
                let fullDesktop = target == nil
                window.setContentSize(CGSize(width: max(fullDesktop ? 575 : 415, size.width * scale),
                                             height: size.height * scale))
                window.center()
            }
            receivedFrame = true
        }
        display.frameImage = frame
    }

    private func connectionFailed(_ error: Error) {
        guard target != nil, receivedFrame else { showError(error); return }
        display.releaseInput()
        inputReady = false
        awaitingFrame = true
        clipboard = nil
        windowClipboard = false
        chatAvailable = false
        chat?.disconnect()
        chat = nil
        finishClipboardRequest()
        toolbarFeedback?.popover.close()
        updateInput()

        let delays = Self.windowRecoveryDelays
        guard !(error is WindowHostRejection), !(error is SSHAuthenticationRequired),
              windowRecoveryAttempt < delays.count else {
            showWindowRecoveryFailure(error)
            return
        }
        let delay = delays[windowRecoveryAttempt]
        windowRecoveryAttempt += 1
        setWindowSubtitle(localized("连接中断 · 自动恢复（%1$@/%2$@）", String(describing: windowRecoveryAttempt), String(describing: delays.count)))
        windowRecovery = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !closed, !Task.isCancelled else { return }
            windowRecovery = nil
            reconnectWindow()
        }
    }

    private func reconnectWindow() {
        wire.cancel()
        wire = makeTransport()
        connect()
    }

    private func showWindowRecoveryFailure(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = localized("暂时无法恢复远端窗口")
        alert.informativeText = error.localizedDescription
        setWindowSubtitle(localized("连接已中断"))
        if error is WindowHostRejection {
            alert.addButton(withTitle: localized("关闭窗口"))
            alert.beginSheetModal(for: window) { [weak self] _ in self?.window.close() }
            return
        }
        let requiresLogin = error is SSHAuthenticationRequired && renewSSH != nil
        alert.addButton(withTitle: requiresLogin ? localized("重新登录 SSH") : localized("重试"))
        if !requiresLogin, renewSSH != nil { alert.addButton(withTitle: localized("重新登录 SSH")) }
        alert.addButton(withTitle: localized("关闭窗口"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, !closed else { return }
            if response == .alertFirstButtonReturn, !requiresLogin {
                windowRecoveryAttempt = 0
                setWindowSubtitle(localized("正在恢复远端窗口…"))
                reconnectWindow()
            } else if let renewSSH, requiresLogin ? response == .alertFirstButtonReturn : response == .alertSecondButtonReturn {
                windowRecovery = Task { [weak self] in
                    let renewed = await renewSSH()
                    guard let self, !closed, !Task.isCancelled else { return }
                    windowRecovery = nil
                    if renewed {
                        windowRecoveryAttempt = 0
                        setWindowSubtitle(localized("正在恢复远端窗口…"))
                        reconnectWindow()
                    } else {
                        showWindowRecoveryFailure(error)
                    }
                }
            } else {
                window.close()
            }
        }
    }

    private func showError(_ error: Error) {
        guard !closed else { return }
        finishClipboardRequest()
        toolbarFeedback?.popover.close()
        inputReady = false
        stopDynamicResolution()
        updateInput()
        chatAvailable = false
        chat?.disconnect()
        let alert = NSAlert()
        alert.messageText = receivedFrame ? localized("远程连接已结束") : localized("无法连接远端")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: localized("关闭窗口"))
        alert.beginSheetModal(for: window) { [weak self] _ in self?.window.close() }
    }

    func windowDidResignKey(_ notification: Notification) {
        display.releaseInput()
        cancelAppsShortcut()
    }

    private func cancelAppsShortcut() {
        appsShortcut?.cancel()
        appsShortcut = nil
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        pairingRecognition?.cancel()
        infoRefresh?.cancel()
        toolbarFeedback?.popover.close()
        finishClipboardRequest()
        stopDynamicResolution()
        cancelAppsShortcut()
        chat?.disconnect()
        display.releaseInput()
        display.send = nil
        connectionTask?.cancel()
        windowRecovery?.cancel()
        wire.cancel()
        onClose()
    }
}

SSHHostKeyProbe.respondToAskpassIfNeeded()
MainActor.assumeIsolated {
    SSHPasswordConnection.respondToAskpassIfNeeded()
    let app = NSApplication.shared
    let viewer = Viewer()
    app.setActivationPolicy(.regular)
    app.delegate = viewer
    withExtendedLifetime(viewer) { app.run() }
}
