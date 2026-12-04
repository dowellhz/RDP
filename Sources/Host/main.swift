import AppKit
import ApplicationServices
import Network

@MainActor
final class Host: NSObject, NSApplicationDelegate {
    private let token = UUID().uuidString.lowercased()
    private var server: WindowServer?
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 350),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let captureButton = NSButton(title: localized("授予屏幕录制权限"), target: nil, action: nil)
    private let controlButton = NSButton(title: localized("授予辅助功能权限"), target: nil, action: nil)
    private let toggle = NSButton(title: localized("开始共享"), target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: localized("尚未共享。"))
    private let rights = NSTextField(labelWithString: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let item = NSMenuItem()
        item.submenu = NSMenu()
        item.submenu?.addItem(withTitle: localized("退出 Remote Window Host"), action: #selector(NSApplication.terminate(_:)),
                             keyEquivalent: "q")
        menu.addItem(item)
        NSApp.mainMenu = menu

        window.title = "Remote Window Host"
        window.isReleasedWhenClosed = false
        let heading = NSTextField(labelWithString: localized("共享 Mac 应用窗口"))
        heading.font = .systemFont(ofSize: 25, weight: .semibold)

        captureButton.target = self
        captureButton.action = #selector(requestCapture)
        controlButton.target = self
        controlButton.action = #selector(requestControl)
        toggle.target = self
        toggle.action = #selector(toggleSharing)
        let permissions = NSStackView(views: [captureButton, controlButton])
        permissions.spacing = 10

        let code = NSTextField(labelWithString: token)
        code.isSelectable = true
        code.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let copy = NSButton(title: localized("复制配对码"), target: self, action: #selector(copyCode))
        let row = NSStackView(views: [code, copy])
        row.spacing = 12

        let helper = NSTextField(wrappingLabelWithString: localized("通过 SSH 转发 127.0.0.1:5901，连接时使用下方配对码。"))
        helper.textColor = .secondaryLabelColor
        rights.textColor = .secondaryLabelColor
        status.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [heading, rights, permissions, helper, row, toggle, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 26),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -26),
            helper.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        refreshPermissions()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) { refreshPermissions() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        SSHPairingCode.clear(token)
    }

    private func refreshPermissions() {
        let capture = CGPreflightScreenCaptureAccess()
        let control = AXIsProcessTrusted()
        let captureStatus = capture ? localized("已允许") : localized("待授权")
        let controlStatus = control ? localized("已允许") : localized("待授权")
        rights.stringValue = localized("屏幕录制：%1$@    辅助功能：%2$@", captureStatus, controlStatus)
        captureButton.isEnabled = !capture
        controlButton.isEnabled = !control
    }

    @objc private func requestCapture() {
        if !CGRequestScreenCaptureAccess() {
            status.stringValue = localized("授权后请退出并重新打开 Remote Window Host。")
        }
        refreshPermissions()
    }

    @objc private func requestControl() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermissions()
    }

    @objc private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
    }

    @objc private func toggleSharing() {
        if let server {
            self.server = nil
            server.stop()
            SSHPairingCode.clear(token)
            toggle.title = localized("开始共享")
            status.stringValue = localized("共享已停止。")
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            status.stringValue = localized("需要先授予屏幕录制权限。")
            return
        }
        let server = WindowServer(token: token)
        self.server = server
        toggle.title = localized("停止共享")
        status.stringValue = localized("正在启动共享…")
        do {
            try server.start { [weak self, weak server] state in
                guard let self, self.server === server else { return }
                switch state {
                case .ready:
                    do {
                        try SSHPairingCode.publish(self.token)
                        self.status.stringValue = localized("正在共享，等待连接。")
                    } catch {
                        self.status.stringValue = localized("正在共享。请使用窗口中的配对码连接。")
                    }
                case .failed(let error), .waiting(let error): self.shareFailed(error)
                default: break
                }
            }
        } catch { shareFailed(error) }
    }

    private func shareFailed(_ error: Error) {
        server?.stop()
        server = nil
        SSHPairingCode.clear(token)
        toggle.title = localized("开始共享")
        status.stringValue = localized("无法开始共享。%1$@", String(describing: error.localizedDescription))
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let host = Host()
    app.setActivationPolicy(.regular)
    app.delegate = host
    withExtendedLifetime(host) { app.run() }
}
