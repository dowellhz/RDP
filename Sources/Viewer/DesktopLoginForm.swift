import AppKit

@MainActor
final class DesktopLoginForm: NSStackView, NSTextFieldDelegate {
    private let method = NSPopUpButton()
    private let username = NSTextField()
    private let password = NSSecureTextField()
    private let passwordLabel = NSTextField(labelWithString: localized("密码"))
    private let usernameLabel = NSTextField(labelWithString: localized("账号"))
    private let remember = NSButton(checkboxWithTitle: localized("保存账号和密码"), target: nil, action: nil)
    private let forget = FleetButton(localized("清除已保存"), kind: .secondary, symbol: nil, target: nil, action: #selector(forgetLogin))
    private let keychainStatus = NSTextField(wrappingLabelWithString: "")
    private let fields: NSGridView
    private var endpoint: DesktopEndpoint?
    private var loadTask: Task<Void, Never>?
    private var didEdit = false

    init() {
        let keychainActions = NSStackView(views: [remember, forget])
        keychainActions.spacing = 10
        fields = NSGridView(views: [
            [NSTextField(labelWithString: localized("认证")), method],
            [usernameLabel, username],
            [passwordLabel, password],
            [NSGridCell.emptyContentView, keychainActions],
            [NSGridCell.emptyContentView, keychainStatus]
        ])
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        method.addItems(withTitles: [localized("Mac 账号与密码"), localized("VNC 密码")])
        method.target = self
        method.action = #selector(changeMethod)
        username.placeholderString = localized("远端 Mac 的登录账号")
        username.font = .systemFont(ofSize: 14)
        password.font = .systemFont(ofSize: 14)
        username.delegate = self
        password.delegate = self
        fields.column(at: 0).xPlacement = .trailing
        fields.column(at: 1).xPlacement = .fill
        fields.columnSpacing = 12
        fields.rowSpacing = 8
        password.widthAnchor.constraint(equalToConstant: 280).isActive = true
        addArrangedSubview(fields)

        remember.target = self
        remember.action = #selector(editRemember)
        remember.isEnabled = false
        remember.toolTip = localized("登录成功后保存到本机钥匙串")
        forget.target = self
        forget.action = #selector(forgetLogin)
        forget.isEnabled = false
        keychainStatus.font = .systemFont(ofSize: 11)
        keychainStatus.textColor = .secondaryLabelColor
        keychainStatus.maximumNumberOfLines = 2
        keychainStatus.preferredMaxLayoutWidth = 280
        fields.row(at: 3).isHidden = true
        fields.row(at: 4).isHidden = true
        keychainStatus.heightAnchor.constraint(equalToConstant: 28).isActive = true
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    var login: DesktopLogin {
        DesktopLogin(password: password.stringValue, username: method.indexOfSelectedItem == 0
            ? username.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            remember: endpoint != nil && remember.state == .on)
    }

    @discardableResult
    func setEndpoint(_ target: DesktopEndpoint?, suggestedUsername: String = "", waitBeforeLoading: Bool = false) -> Task<Void, Never>? {
        guard endpoint != target else { return loadTask }
        endpoint = target
        loadTask?.cancel()
        method.selectItem(at: 0)
        username.stringValue = suggestedUsername
        password.stringValue = ""
        remember.state = .off
        remember.isEnabled = target != nil
        forget.isEnabled = false
        fields.row(at: 3).isHidden = target == nil
        fields.row(at: 4).isHidden = target == nil
        didEdit = false
        setStatus("")
        refresh()
        guard let target else { loadTask = nil; return nil }
        setStatus(localized("勾选后，登录成功时保存到本机钥匙串。"))
        let task = Task { [weak self] in
            if waitBeforeLoading { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            do {
                let saved = try await DesktopCredentials.shared.read(for: target)
                guard !Task.isCancelled, let self, let saved else { return }
                forget.isEnabled = true
                guard !didEdit else { return }
                method.selectItem(at: saved.username == nil ? 1 : 0)
                username.stringValue = saved.username ?? ""
                password.stringValue = saved.password
                remember.state = .on
                refresh()
            } catch {
                if !Task.isCancelled { self?.setStatus(localized("无法读取钥匙串。%1$@", String(describing: error.localizedDescription))) }
            }
        }
        loadTask = task
        return task
    }

    @objc private func forgetLogin() {
        guard let endpoint else { return }
        loadTask?.cancel()
        forget.isEnabled = false
        Task { [weak self] in
            do {
                try await DesktopCredentials.shared.forget(endpoint)
                guard let self, self.endpoint == endpoint else { return }
                password.stringValue = ""
                username.stringValue = ""
                remember.state = .off
                setStatus(localized("已清除该设备保存的登录资料。"))
            } catch {
                guard let self, self.endpoint == endpoint else { return }
                forget.isEnabled = true
                setStatus(localized("无法清除已保存的登录资料。%1$@", String(describing: error.localizedDescription)))
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) { didEdit = true }
    @objc private func editRemember() { didEdit = true }

    @objc private func changeMethod() {
        didEdit = true
        password.stringValue = ""
        refresh()
    }

    private func setStatus(_ message: String) {
        keychainStatus.stringValue = message
    }

    private func refresh() {
        let mac = method.indexOfSelectedItem == 0
        fields.row(at: 1).isHidden = !mac
        passwordLabel.stringValue = mac ? localized("密码") : localized("VNC 密码")
        password.placeholderString = mac ? localized("远端 Mac 的登录密码") : localized("允许无密码的 VNC 服务可留空")
    }

    var initialField: NSTextField { method.indexOfSelectedItem == 0 ? username : password }
}

@MainActor
func promptDesktopLogin(in window: NSWindow, title: String, message: String,
                        endpoint: DesktopEndpoint? = nil, username: String = "") async -> DesktopLogin? {
    let form = DesktopLoginForm()
    await form.setEndpoint(endpoint, suggestedUsername: username)?.value
    let prompt = FleetFormPanel(title: title, explanation: message, form: form, primary: localized("连接"),
                                firstResponder: form.initialField) {
        try form.login.validate()
    }
    return await prompt.present(on: window) ? form.login : nil
}
