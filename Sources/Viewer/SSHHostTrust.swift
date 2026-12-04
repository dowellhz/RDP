import AppKit

struct SSHHostFingerprint: Equatable {
    let algorithm: String
    let value: String

    init?(transcript: String) {
        let prefix = "debug1: Server host key: "
        guard let line = transcript.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(prefix) }) else { return nil }
        let fields = line.dropFirst(prefix.count).split(separator: " ")
        guard fields.count == 2, Self.isFingerprint(String(fields[1])) else { return nil }
        algorithm = String(fields[0])
        value = String(fields[1])
    }

    static func isFingerprint(_ value: String) -> Bool {
        guard value.hasPrefix("SHA256:"), value.count == 50 else { return false }
        return Data(base64Encoded: String(value.dropFirst(7)) + "=")?.count == 32
    }
}

enum SSHHostKeyProbe {
    enum Status {
        case trusted(SSHHostFingerprint?)
        case unknown(SSHHostFingerprint)
    }

    private static let approvalVariable = "REMOTE_WINDOW_APPROVED_SSH_FINGERPRINT"

    static func check(_ mac: ManagedMac) async throws -> Status {
        let result = try await connect(mac)
        if result.output.split(whereSeparator: \.isNewline).contains(where: {
            $0.hasPrefix("debug1: Host ") && $0.contains(" is known and matches ")
        }) {
            return .trusted(SSHHostFingerprint(transcript: result.output))
        }
        if result.output.split(whereSeparator: \.isNewline).contains(where: {
            $0.hasPrefix("No ") && $0.contains("host key is known for")
        }), let fingerprint = SSHHostFingerprint(transcript: result.output) {
            return .unknown(fingerprint)
        }
        let details = result.output.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("debug") }.joined(separator: "\n")
        throw RemoteError(RemoteAdmin.sshFailureExplanation(mac, output: details)
            ?? (details.isEmpty ? localized("无法核对远端 SSH 主机密钥。") : details))
    }

    static func save(_ fingerprint: SSHHostFingerprint, for mac: ManagedMac) async throws {
        _ = try await connect(mac, approved: fingerprint)
        guard case .trusted(let saved) = try await check(mac), saved == fingerprint else {
            throw RemoteError(localized("无法确认这把 SSH 主机密钥已保存。请重新核对远端指纹后再试。"))
        }
    }

    // OpenSSH presents the fingerprint from its live handshake and writes known_hosts itself.
    // Returning the fingerprint instead of "yes" binds approval to exactly the key displayed.
    static func respondToAskpassIfNeeded() {
        guard let approved = ProcessInfo.processInfo.environment[approvalVariable] else { return }
        let prompt = CommandLine.arguments.dropFirst().first ?? ""
        let words = prompt.split(whereSeparator: \.isWhitespace)
        if SSHHostFingerprint.isFingerprint(approved),
           prompt.hasPrefix("The authenticity of host "),
           prompt.contains("continue connecting (yes/no/[fingerprint])"),
           words.contains(where: { $0 == Substring(approved) }) {
            print(approved)
        } else {
            print("no")
        }
        exit(0)
    }

    private static func connect(_ mac: ManagedMac, approved: SSHHostFingerprint? = nil) async throws -> RemoteAdmin.CommandResult {
        guard mac.validSSH else { throw RemoteError(localized("SSH 地址、账号或端口无效。")) }
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment.removeValue(forKey: approvalVariable)
        var options = [
            "-v", "-T", "-o", "ConnectTimeout=7",
            "-o", "NumberOfPasswordPrompts=0", "-o", "PreferredAuthentications=none",
            "-o", "ControlPath=none", "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no",
            "-o", "UpdateHostKeys=no", "-o", "VerifyHostKeyDNS=no", "-o", "FingerprintHash=sha256"
        ]
        if let approved {
            guard let executable = Bundle.main.executableURL else { throw RemoteError(localized("无法找到 SSH 确认程序。")) }
            options += ["-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask"]
            environment["SSH_ASKPASS"] = executable.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment[approvalVariable] = approved.value
        } else {
            options += ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes"]
            environment["SSH_ASKPASS_REQUIRE"] = "never"
        }
        options += ["-p", String(mac.sshPort), "--", "\(mac.sshUser)@\(mac.host)", "/usr/bin/true"]
        return try await RemoteAdmin.process("/usr/bin/ssh", options, environment: environment, timeout: 12)
    }
}

@MainActor
final class SSHHostTrust {
    private var checks: [String: Task<Bool, Error>] = [:]
    private var lastCheck: Task<Bool, Error>?

    func ensure(_ mac: ManagedMac) async throws -> Bool {
        let key = DesktopEndpoint(host: mac.host, port: mac.sshPort).keychainAccount
        if let task = checks[key] { return try await task.value }
        let previous = lastCheck
        let task = Task {
            if let previous { _ = await previous.result }
            guard case .unknown(let fingerprint) = try await SSHHostKeyProbe.check(mac) else { return true }
            let value = NSTextField(labelWithString: fingerprint.value)
            value.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            value.isSelectable = true
            let prompt = FleetFormPanel(title: localized("首次连接 SSH"),
                explanation: localized("%1$@ · %2$@:%3$@\n请在远端核对这把 %4$@ 主机密钥的指纹。确认一致后，Remote Window 会保存它并继续连接。", String(describing: mac.label), String(describing: mac.host), String(describing: mac.sshPort), String(describing: fingerprint.algorithm)),
                form: value, primary: localized("信任并保存")) {}
            guard prompt.runModal() else { return false }
            try await SSHHostKeyProbe.save(fingerprint, for: mac)
            return true
        }
        checks[key] = task
        lastCheck = task
        defer {
            checks[key] = nil
            if checks.isEmpty { lastCheck = nil }
        }
        return try await task.value
    }
}
