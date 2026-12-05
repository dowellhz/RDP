import AppKit

struct SSHLogin {
    fileprivate let connection: SSHPasswordConnection?
    static let key = SSHLogin(connection: nil)

    var options: [String] {
        guard let connection else { return RemoteAdmin.sshOptions }
        return ["-o", "ControlPath=\(connection.socket.path)", "-o", "ControlMaster=no"] + RemoteAdmin.sshOptions
    }
}

final class SSHPasswordConnection: @unchecked Sendable {
    private static let promptUser = "REMOTE_WINDOW_SSH_PROMPT_USER"
    private static let promptHost = "REMOTE_WINDOW_SSH_PROMPT_HOST"
    private let directory: URL
    private let mac: ManagedMac
    let socket: URL

    init(mac: ManagedMac) throws {
        self.mac = mac
        directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("rw-ssh-" + UUID().uuidString)
        socket = directory.appendingPathComponent("s")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        child.arguments = controlArguments("exit")
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [directory] _ in try? FileManager.default.removeItem(at: directory) }
        do { try child.run() }
        catch { try? FileManager.default.removeItem(at: directory) }
    }

    func start() async throws {
        guard let executable = Bundle.main.executableURL else { throw RemoteError(localized("无法打开 SSH 密码输入窗口。")) }
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["SSH_ASKPASS"] = executable.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment[Self.promptUser] = mac.sshUser
        environment[Self.promptHost] = mac.label
        let arguments = [
            "-f", "-N", "-T", "-o", "ControlPath=\(socket.path)", "-o", "ControlMaster=yes",
            "-o", "ControlPersist=2m", "-o", "StreamLocalBindMask=0177",
            "-o", "BatchMode=no", "-o", "PreferredAuthentications=password",
            "-o", "NumberOfPasswordPrompts=1", "-o", "PasswordAuthentication=yes",
            "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=7",
            "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no",
            "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2",
            "-p", String(mac.sshPort), "--", "\(mac.sshUser)@\(mac.host)"
        ]
        let result = try await RemoteAdmin.process("/usr/bin/ssh", arguments, environment: environment, timeout: 180)
        guard result.code == 0, await isAvailable() else {
            let details = RemoteAdmin.sshFailureExplanation(mac, output: result.output) ?? result.output
            throw RemoteError(localized("SSH 密码登录未完成。请核对远端 Mac 的登录短名称和密码后再试。\n\n%1$@", String(describing: details)))
        }
    }

    func isAvailable() async -> Bool {
        guard FileManager.default.fileExists(atPath: socket.path) else { return false }
        return (try? await RemoteAdmin.process("/usr/bin/ssh", controlArguments("check"), timeout: 7))?.code == 0
    }

    private func controlArguments(_ operation: String) -> [String] {
        ["-S", socket.path, "-O", operation, "-p", String(mac.sshPort), "--", "\(mac.sshUser)@\(mac.host)"]
    }

    @MainActor
    static func respondToAskpassIfNeeded() {
        let environment = ProcessInfo.processInfo.environment
        guard let account = environment[promptUser], let host = environment[promptHost] else { return }
        let question = CommandLine.arguments.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard question.hasPrefix(account + "@"), question.hasSuffix("'s password:") else { exit(1) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let field = NSSecureTextField()
            field.placeholderString = localized("远端 Mac 登录密码")
            field.widthAnchor.constraint(equalToConstant: 350).isActive = true
            var password = ""
            let prompt = FleetFormPanel(title: localized("SSH 登录"),
                explanation: localized("%1$@ · %2$@\n请输入远端 Mac 的登录密码。", String(describing: host), String(describing: account)),
                form: field, primary: localized("登录"), firstResponder: field) {
                let text = field.stringValue
                guard !text.isEmpty else { throw RemoteError(localized("请输入 SSH 密码。")) }
                guard !text.contains(where: { $0.isNewline || $0 == "\0" }) else {
                    throw RemoteError(localized("密码不能包含换行或空字符。"))
                }
                password = text
            }
            app.activate(ignoringOtherApps: true)
            guard prompt.runModal() else { exit(1) }
            print(password)
            exit(0)
        }
        app.run()
        exit(1)
    }
}

@MainActor
final class SSHLoginManager {
    private let trust = SSHHostTrust()
    private var connections: [String: SSHPasswordConnection] = [:]
    private var attempts: [String: Task<SSHLogin?, Error>] = [:]
    private var lastAttempt: Task<SSHLogin?, Error>?

    private func connectionKey(_ mac: ManagedMac) -> String {
        mac.sshUser + "@" + DesktopEndpoint(host: mac.host, port: mac.sshPort).keychainAccount
    }

    func reusableLogin(to mac: ManagedMac) async throws -> SSHLogin? {
        let key = connectionKey(mac)
        if let connection = connections[key], await connection.isAvailable() {
            return SSHLogin(connection: connection)
        }
        let result = try await RemoteAdmin.checkSSHLogin(mac)
        if result.code == 0 { return .key }
        if let detail = RemoteAdmin.sshFailureExplanation(mac, output: result.output) {
            throw CLIError(code: "ssh_unavailable", message: detail)
        }
        return nil
    }

    func login(to mac: ManagedMac) async throws -> SSHLogin? {
        let key = connectionKey(mac)
        if let attempt = attempts[key] { return try await attempt.value }
        let previous = lastAttempt
        let attempt = Task<SSHLogin?, Error> {
            if let previous { _ = await previous.result }
            if let connection = connections[key], await connection.isAvailable() {
                return SSHLogin(connection: connection)
            }
            connections[key] = nil
            guard try await trust.ensure(mac) else { return nil }
            let result = try await RemoteAdmin.checkSSHLogin(mac)
            if result.code == 0 { return .key }
            guard result.output.split(whereSeparator: \.isNewline).contains(where: {
                guard let methods = $0.range(of: ": Permission denied (") else { return false }
                return $0[methods.upperBound...].prefix { $0 != ")" }.split(separator: ",").contains("password")
            }) else {
                throw RemoteError(RemoteAdmin.sshFailureExplanation(mac, output: result.output)
                    ?? (result.output.isEmpty ? localized("无法完成 SSH 登录。") : result.output))
            }
            let connection = try SSHPasswordConnection(mac: mac)
            try await connection.start()
            connections[key] = connection
            return SSHLogin(connection: connection)
        }
        attempts[key] = attempt
        lastAttempt = attempt
        defer {
            attempts[key] = nil
            if attempts.isEmpty { lastAttempt = nil }
        }
        return try await attempt.value
    }
}
