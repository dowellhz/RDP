import Darwin
import Foundation
import os

struct ManagedMac: Identifiable, Codable {
    var id = UUID()
    var name: String
    var host: String
    var vncPort: UInt16 = 5900
    var sshUser: String
    var sshPort: UInt16 = 22
    var groups: String
    var notes: String
    var wakeMAC: String?
    var wakeBroadcast: String?

    var label: String { name.isEmpty ? host : name }
    var groupNames: [String] {
        groups.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var validHost: Bool {
        !host.isEmpty && !host.hasPrefix("-") &&
        host.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:_").contains($0) }
    }

    var validSSH: Bool {
        validHost && sshPort > 0 && !sshUser.isEmpty && !sshUser.hasPrefix("-") &&
        sshUser.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-").contains($0) }
    }
}

enum AdminAction: String, Codable, CaseIterable {
    case check, inventory, software, usage, storage, network, find, upload, download, install
    case open, launch, quit, createFolder, trash, message, lock, sleep, wake, restart, shutdown, logout

    enum Category: CaseIterable {
        case diagnostics, files, system

        var title: String {
            switch self {
            case .diagnostics: return localized("诊断与报告")
            case .files: return localized("文件与软件")
            case .system: return localized("远程操作")
            }
        }
    }

    var category: Category {
        switch self {
        case .check, .inventory, .software, .usage, .storage, .network: return .diagnostics
        case .find, .upload, .download, .install, .open, .launch, .quit, .createFolder, .trash: return .files
        case .message, .lock, .sleep, .wake, .restart, .shutdown, .logout: return .system
        }
    }

    var title: String {
        switch self {
        case .check: return localized("连接诊断")
        case .inventory: return localized("硬件与系统")
        case .software: return localized("应用清单")
        case .usage: return localized("登录记录")
        case .storage: return localized("存储报告")
        case .network: return localized("网络配置")
        case .find: return localized("Spotlight 文件搜索")
        case .upload: return localized("上传文件或文件夹")
        case .download: return localized("下载文件或文件夹")
        case .install: return localized("安装软件")
        case .open: return localized("打开应用或文件")
        case .launch: return localized("启动应用")
        case .quit: return localized("退出应用")
        case .createFolder: return localized("创建文件夹")
        case .trash: return localized("移到远端废纸篓")
        case .message: return localized("在远端显示消息")
        case .lock: return localized("锁定屏幕")
        case .sleep: return localized("睡眠")
        case .wake: return localized("网络唤醒")
        case .restart: return localized("重启")
        case .shutdown: return localized("关机")
        case .logout: return localized("退出当前登录")
        }
    }

    var argumentLabel: String? {
        switch self {
        case .find: return localized("文件名包含")
        case .upload: return localized("远端目标目录的绝对路径")
        case .download, .createFolder, .open, .trash: return localized("远端绝对路径")
        case .launch: return localized("应用名称、Bundle ID 或绝对路径，例如 Safari")
        case .quit: return localized("应用的 Bundle ID，例如 com.apple.TextEdit")
        case .message: return localized("消息正文")
        default: return nil
        }
    }

    var requiresLocalItem: Bool { self == .upload || self == .download || self == .install }
    var requiresSSH: Bool { self != .check && self != .wake }
    var needsConfirmation: Bool { [.install, .quit, .trash, .sleep, .restart, .shutdown, .logout].contains(self) }
    var showInPicker: Bool { self != .launch }
}

struct AdminPlan: Codable {
    let action: AdminAction
    var argument = ""
    var localPath: String?

    func validate() throws {
        if [.upload, .download, .open, .createFolder, .trash].contains(action), !argument.hasPrefix("/") {
            throw RemoteError(localized("请输入以 / 开头的远端绝对路径。"))
        }
        if action.argumentLabel != nil && argument.isEmpty { throw RemoteError(localized("请填写任务参数。")) }
        if argument.utf8.count > 4096 || argument.contains(where: { $0.isNewline || $0 == "\0" }) {
            throw RemoteError(localized("参数过长或含换行。"))
        }
        if action == .launch, argument.hasPrefix("-") {
            throw RemoteError(localized("应用名称或路径不能以 - 开头。"))
        }
        if action.requiresLocalItem {
            var isDirectory: ObjCBool = false
            guard let localPath, FileManager.default.fileExists(atPath: localPath, isDirectory: &isDirectory) else {
                throw RemoteError(localized("请选择可访问的本地文件或文件夹。"))
            }
            if action == .download && !isDirectory.boolValue { throw RemoteError(localized("请选择本地下载目录。")) }
            if action == .install {
                let ext = URL(fileURLWithPath: localPath).pathExtension.lowercased()
                let validApp = ext == "app" && isDirectory.boolValue &&
                    FileManager.default.fileExists(atPath: URL(fileURLWithPath: localPath).appendingPathComponent("Contents/Info.plist").path)
                let validArchiveOrPkg = (ext == "zip" || ext == "pkg") && !isDirectory.boolValue
                guard validApp || validArchiveOrPkg else {
                    throw RemoteError(localized("请选择 .app 应用、.zip 压缩包或 .pkg 安装包。"))
                }
            }
        }
    }
}

struct TaskResult: Codable {
    var deviceID: UUID? = nil
    let host: String
    let succeeded: Bool
    let output: String
}

struct AdminJob: Identifiable, Codable {
    var id = UUID()
    let plan: AdminPlan
    let devices: [ManagedMac]
    var scheduled: Date
    var started: Date?
    var finished: Date?
    var results: [TaskResult] = []
}

struct AdminTemplate: Identifiable, Codable {
    var id = UUID()
    let name: String
    let plan: AdminPlan
}

struct FleetData: Codable {
    var devices: [ManagedMac] = []
    var jobs: [AdminJob] = []
    var templates: [AdminTemplate] = []
}

func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

enum RemoteAdmin {
    static func run(_ plan: AdminPlan, on mac: ManagedMac, login: SSHLogin = .key, timeout: Int = 900) async -> TaskResult {
        do {
            try plan.validate()
            if plan.action == .check { return try await diagnose(mac) }
            if plan.action == .wake { return try wake(mac) }
            guard mac.validSSH else { throw RemoteError(localized("请先在设备资料中填写有效的 SSH 主机和账号。")) }

            let result: CommandResult
            if plan.action == .upload || plan.action == .download || plan.action == .install {
                result = try await transfer(plan, mac: mac, login: login)
            } else {
                result = try await ssh(mac, login: login, command: try remoteCommand(plan), timeout: timeout)
            }
            let succeeded = result.code == 0
            var output = result.output
            if output.isEmpty {
                output = succeeded ? localized("已完成") : localized("退出状态 %1$@", String(describing: result.code))
            } else if !succeeded, let guidance = sshFailureExplanation(mac, output: output) {
                output = guidance
            }
            return TaskResult(deviceID: mac.id, host: mac.label, succeeded: succeeded, output: output)
        } catch {
            return TaskResult(deviceID: mac.id, host: mac.label, succeeded: false, output: error.localizedDescription)
        }
    }

    static func sshFailureExplanation(_ mac: ManagedMac, output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline)
        if lines.contains(where: { $0.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") }) {
            return localized("远端 %1$@ 的 SSH 主机密钥与本机记录不一致。请先在远端核对主机指纹。\n\n%2$@", String(describing: mac.label), String(describing: output))
        }
        if lines.contains(where: { $0.hasPrefix("No ") && $0.contains("host key is known for") }) {
            let command = "ssh -o StrictHostKeyChecking=ask -p \(mac.sshPort) -- \(mac.sshUser)@\(mac.host)"
            return localized("本机尚未信任 %1$@ 的 SSH 主机密钥。请在本机终端运行下面的命令。与远端显示的主机指纹核对一致后，确认信任并重试。\n\n%2$@\n\n%3$@", String(describing: mac.label), String(describing: command), String(describing: output))
        }
        let refused = lines.contains {
            $0.hasPrefix("ssh: connect to host ") && $0.hasSuffix("Connection refused")
        }
        guard refused else { return nil }
        return localized("远端 %1$@ 的 SSH 端口 %2$@ 拒绝连接。请在远端开启「系统设置 → 通用 → 共享 → 远程登录」，并核对端口。\n\n%3$@", String(describing: mac.label), String(describing: mac.sshPort), String(describing: output))
    }

    private static func diagnose(_ mac: ManagedMac) async throws -> TaskResult {
        guard mac.validHost else { throw RemoteError(localized("主机地址无效。")) }
        let (screen, admin) = await connectionPorts(mac)
        return TaskResult(deviceID: mac.id, host: mac.label, succeeded: screen.reachable || admin.reachable,
                          output: localized("VNC %1$@ · %2$@\nSSH %3$@ · %4$@",
                                            String(screen.port), screen.detail, String(admin.port), admin.detail))
    }

    static func connectionPorts(_ mac: ManagedMac) async -> (CLIPort, CLIPort) {
        async let vnc = probe(host: mac.host, port: mac.vncPort)
        async let ssh = probe(host: mac.host, port: mac.sshPort)
        let (screen, admin) = await (vnc, ssh)
        return (CLIPort(service: "vnc", port: mac.vncPort, reachable: screen.open, detail: screen.info),
                CLIPort(service: "ssh", port: mac.sshPort, reachable: admin.open, detail: admin.info))
    }

    private static func probe(host: String, port: UInt16) async -> (open: Bool, info: String) {
        guard port > 0 else { return (false, "Invalid port") }
        let wire = Wire(host: host, port: port)
        let elapsed = ContinuousClock.now
        let stream = AsyncStream.makeStream(of: (Bool, String).self, bufferingPolicy: .bufferingOldest(1))
        wire.connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let milliseconds = elapsed.duration(to: .now).components
                let value = milliseconds.seconds * 1000 + milliseconds.attoseconds / 1_000_000_000_000_000
                stream.continuation.yield((true, localized("可达（%1$@ ms）", String(describing: value))))
            case .failed(let error):
                stream.continuation.yield((false, error.localizedDescription))
            default:
                break
            }
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { stream.continuation.yield((false, localized("TCP 连接超时"))) }
        }
        wire.start()
        defer {
            timeout.cancel()
            stream.continuation.finish()
            wire.cancel()
        }
        return await stream.stream.first(where: { _ in true }) ?? (false, localized("已取消"))
    }

    private static func wake(_ mac: ManagedMac) throws -> TaskResult {
        let hex = mac.wakeMAC?.filter { $0 != ":" && $0 != "-" } ?? ""
        guard hex.count == 12, let broadcast = mac.wakeBroadcast else {
            throw RemoteError(localized("请在设备资料中设置 MAC 地址和 IPv4 广播地址。"))
        }
        let pairs = Array(hex)
        let address = stride(from: 0, to: 12, by: 2).compactMap { index in
            UInt8(String(pairs[index...(index + 1)]), radix: 16)
        }
        guard address.count == 6 else { throw RemoteError(localized("唤醒用 MAC 地址无效。")) }
        var endpoint = sockaddr_in()
        endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        endpoint.sin_family = sa_family_t(AF_INET)
        endpoint.sin_port = in_port_t(9).bigEndian
        guard inet_pton(AF_INET, broadcast, &endpoint.sin_addr) == 1 else {
            throw RemoteError(localized("唤醒广播 IP 无效。"))
        }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw posixFailure()
        }
        let packet = [UInt8](repeating: 255, count: 6) + (0..<16).flatMap { _ in address }
        let sent = packet.withUnsafeBytes { bytes in
            withUnsafePointer(to: &endpoint) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { throw posixFailure() }
        return TaskResult(deviceID: mac.id, host: mac.label, succeeded: true, output: localized("已发送唤醒包。"))
    }

    private static func posixFailure() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    static let sshOptions = [
        "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=7",
        "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2"
    ]

    static func checkSSHLogin(_ mac: ManagedMac) async throws -> CommandResult {
        try await ssh(mac, login: .key, command: "/usr/bin/true", timeout: 12)
    }

    static func windowHostPairingCode(_ mac: ManagedMac, login: SSHLogin) async -> String? {
        let command = """
        file="$HOME/Library/Application Support/Remote Window Host/ssh-pairing/token"
        if [ -f "$file" ] && [ ! -L "$file" ] && [ -O "$file" ]; then
            /usr/bin/head -c 64 "$file"
        fi
        """
        guard let result = try? await ssh(mac, login: login, command: command, timeout: 8), result.code == 0 else { return nil }
        let token = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return UUID(uuidString: token) == nil ? nil : token
    }

    private static func ssh(_ mac: ManagedMac, login: SSHLogin, command: String, timeout: Int = 900) async throws -> CommandResult {
        try await process("/usr/bin/ssh", login.options + ["-p", String(mac.sshPort), "--", "\(mac.sshUser)@\(mac.host)", command],
                          timeout: timeout)
    }

    static func transferCLIFile(_ request: CLIRequest, mac: ManagedMac, login: SSHLogin) async throws -> String? {
        guard let id = request.transfer, let path = request.value, path.hasPrefix("/"),
              path.utf8.count <= 4096, !path.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw CLIError(code: "invalid_transfer", message: "A valid absolute remote path is required.")
        }
        let directory = try CLIInbox.transferDirectory(id)
        let host = mac.host.contains(":") ? "[\(mac.host)]" : mac.host
        let remote = "\(mac.sshUser)@\(host):"
        let arguments = login.options + ["-P", String(mac.sshPort), "--"]
        func copy(_ paths: [String]) async throws {
            let result = try await process("/usr/bin/scp", arguments + paths, timeout: 85)
            guard result.code == 0 else { throw CLIError(code: "transfer_failed", message: result.output) }
        }

        if request.command == .download {
            let file = directory.appendingPathComponent("download")
            try await copy([remote + scpLiteral(path), file.path])
            guard CLIInbox.regularFile(file) else {
                throw CLIError(code: "invalid_transfer", message: "The remote path did not produce a regular file.")
            }
            return nil
        }
        guard let name = request.fileName, !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw CLIError(code: "invalid_transfer", message: "A regular local file with a valid name is required.")
        }
        let source = directory.appendingPathComponent(name)
        guard CLIInbox.regularFile(source) else {
            throw CLIError(code: "invalid_transfer", message: "The staged upload file is unavailable.")
        }
        let prefix = path + (path.hasSuffix("/") ? "" : "/") + ".remote-window-upload."
        let prepared = try await ssh(mac, login: login, command: "/usr/bin/mktemp -d \(shellQuoted(prefix + "XXXXXXXXXX"))", timeout: 8)
        let staging = prepared.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = staging.dropFirst(prefix.count)
        guard prepared.code == 0, staging.hasPrefix(prefix), suffix.count == 10,
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw CLIError(code: "transfer_failed", message: "Could not stage an upload in the remote directory. \(prepared.output)")
        }
        let uploaded = staging + "/" + name
        let clean = "/bin/rm -f \(shellQuoted(uploaded)); /bin/rmdir \(shellQuoted(staging))"
        do {
            try await copy([source.path, remote + staging + "/"])
            let result = try await ssh(mac, login: login, command: """
                trap \(shellQuoted(clean)) EXIT
                /bin/ln \(shellQuoted(uploaded)) \(shellQuoted(path))
                """, timeout: 8)
            guard result.code == 0 else { throw CLIError(code: "transfer_failed", message: result.output) }
        } catch {
            _ = try? await ssh(mac, login: login, command: clean, timeout: 6)
            throw error
        }
        return path + (path.hasSuffix("/") ? "" : "/") + name
    }

    private static func scpLiteral(_ path: String) -> String {
        path.reduce(into: "") { escaped, character in
            if "\\*?[]".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
    }

    /// Installs a staged `.app` zip or `.pkg` file uploaded via the local CLI.
    static func installCLIFile(_ request: CLIRequest, mac: ManagedMac, login: SSHLogin) async throws -> String {
        guard let id = request.transfer, let name = request.fileName,
              !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw CLIError(code: "invalid_transfer", message: "A staged installer file is required.")
        }
        let source = try CLIInbox.transferDirectory(id).appendingPathComponent(name)
        guard CLIInbox.regularFile(source) else {
            throw CLIError(code: "invalid_transfer", message: "The staged installer file is unavailable.")
        }
        let result = try await install(localFile: source, mac: mac, login: login)
        guard result.code == 0 else { throw CLIError(code: "install_failed", message: result.output) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func install(localFile: URL, mac: ManagedMac, login: SSHLogin) async throws -> CommandResult {
        let host = mac.host.contains(":") ? "[\(mac.host)]" : mac.host
        let remote = "\(mac.sshUser)@\(host):"
        let base = login.options + ["-P", String(mac.sshPort), "-r", "--"]
        let ext = localFile.pathExtension.lowercased()
        var tempZip: URL?
        defer { if let tempZip { try? FileManager.default.removeItem(at: tempZip) } }

        let payloadURL: URL
        let remoteName: String
        if ext == "app" {
            let zipURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("remote-window-\(UUID().uuidString).zip")
            let archive = try await process("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", localFile.path, zipURL.path],
                                            timeout: 120)
            guard archive.code == 0 else { return archive }
            tempZip = zipURL
            payloadURL = zipURL
            remoteName = "payload.zip"
        } else {
            payloadURL = localFile
            remoteName = ext == "zip" ? "payload.zip" : "payload.pkg"
        }

        let staging = try await ssh(mac, login: login, command: "/usr/bin/mktemp -d /private/tmp/remote-window.XXXXXXXXXX")
        guard staging.code == 0 else { return staging }
        let directory = staging.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = directory.dropFirst("/private/tmp/remote-window.".count)
        guard directory.hasPrefix("/private/tmp/remote-window."), suffix.count == 10,
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw RemoteError(localized("远端未返回有效的安装暂存目录。"))
        }
        let payload = directory + "/" + remoteName
        let clean = "/bin/rm -rf \(shellQuoted(directory))"
        do {
            let copy = try await process("/usr/bin/scp", base + [payloadURL.path, remote + payload])
            if copy.code != 0 {
                _ = try? await ssh(mac, login: login, command: clean)
                return copy
            }
            if remoteName == "payload.pkg" {
                return try await ssh(mac, login: login, command: "trap \(shellQuoted(clean)) EXIT; /usr/bin/sudo -n /usr/sbin/installer -pkg \(shellQuoted(payload)) -target /")
            }
            let command = """
            set -e
            trap \(shellQuoted(clean)) EXIT
            extract=\(shellQuoted(directory + "/extract"))
            /bin/mkdir -p "$extract"
            /usr/bin/ditto -x -k --sequesterRsrc \(shellQuoted(payload)) "$extract"
            app=$(/usr/bin/find "$extract" -maxdepth 2 -type d -name '*.app' -print | /usr/bin/head -n 1)
            [ -n "$app" ] || { echo "No .app bundle found in archive." >&2; exit 1; }
            name=$(/usr/bin/basename "$app")
            [ -n "$name" ] && [ "$name" != "." ] && [ "$name" != ".." ]
            if [ -d "$HOME/Applications/$name" ]; then
                dest_dir="$HOME/Applications"
            elif [ -d "/Applications/$name" ] && [ -w "/Applications" ] && [ -w "/Applications/$name" ]; then
                dest_dir="/Applications"
            elif [ -d "/Applications/$name" ] && [ ! -w "/Applications/$name" ]; then
                dest_dir="$HOME/Applications"
            elif [ -w "/Applications" ]; then
                dest_dir="/Applications"
            else
                dest_dir="$HOME/Applications"
            fi
            /bin/mkdir -p "$dest_dir"
            dest="$dest_dir/$name"
            bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
            if [ -n "$bundle_id" ]; then
                /usr/bin/osascript -e 'on run argv' -e 'tell application id (item 1 of argv) to quit' -e 'end run' "$bundle_id" >/dev/null 2>&1 || true
                for _ in 1 2 3 4 5; do
                    /usr/bin/pgrep -f "$dest/Contents/MacOS/" >/dev/null 2>&1 || break
                    /bin/sleep 0.3
                done
                if /usr/bin/pgrep -f "$dest/Contents/MacOS/" >/dev/null 2>&1; then
                    /usr/bin/pkill -f "$dest/Contents/MacOS/" >/dev/null 2>&1 || true
                    /bin/sleep 0.2
                fi
            fi
            if [ -e "$dest" ]; then
                backup=\(shellQuoted(directory + "/previous"))
                /bin/mv "$dest" "$backup"
                if ! /bin/mv "$app" "$dest"; then
                    /bin/mv "$backup" "$dest" >/dev/null 2>&1 || true
                    exit 1
                fi
            else
                /bin/mv "$app" "$dest"
            fi
            printf '%s\\n' "$dest"
            """
            return try await ssh(mac, login: login, command: command)
        } catch {
            _ = try? await ssh(mac, login: login, command: clean)
            throw error
        }
    }

    private static func transfer(_ plan: AdminPlan, mac: ManagedMac, login: SSHLogin) async throws -> CommandResult {
        guard let local = plan.localPath else { throw RemoteError(localized("缺少本地路径。")) }
        let host = mac.host.contains(":") ? "[\(mac.host)]" : mac.host
        let remote = "\(mac.sshUser)@\(host):"
        let base = login.options + ["-P", String(mac.sshPort), "-r", "--"]
        switch plan.action {
        case .upload:
            let directory = try await ssh(mac, login: login, command: "/bin/test -d \(shellQuoted(plan.argument))")
            guard directory.code == 0 else {
                if directory.code == 1 { throw RemoteError(localized("远端目标目录不存在或当前账号无权访问。")) }
                return directory
            }
            return try await process("/usr/bin/scp", base + [local, remote + plan.argument])
        case .download:
            let deviceFolder = URL(fileURLWithPath: local, isDirectory: true)
                .appendingPathComponent(mac.id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: deviceFolder, withIntermediateDirectories: true)
            let literal = scpLiteral(plan.argument)
            let result = try await process("/usr/bin/scp", base + [remote + literal, deviceFolder.path])
            return CommandResult(code: result.code, output: result.output + localized("\n本地目录：%1$@", String(describing: deviceFolder.path)))
        default:
            return try await install(localFile: URL(fileURLWithPath: local), mac: mac, login: login)
        }
    }

    static func remoteCommand(_ plan: AdminPlan) throws -> String {
        let value = shellQuoted(plan.argument)
        switch plan.action {
        case .inventory: return "/usr/sbin/system_profiler SPHardwareDataType SPSoftwareDataType SPDisplaysDataType -json -detailLevel mini"
        case .software:
            return """
            for folder in /Applications /System/Applications "$HOME/Applications"; do
                if [ -d "$folder" ]; then
                    /usr/bin/find "$folder" -maxdepth 3 -type d -name '*.app' -prune -print0
                fi
            done | /usr/bin/xargs -0 /bin/sh -c '
                for app do
                    version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist" 2>/dev/null) || version=""
                    printf "%s\t%s\n" "$version" "$app"
                done
            ' --
            """
        case .usage: return "/usr/bin/last -20"
        case .storage: return "/bin/df -kP"
        case .network: return "/usr/sbin/networksetup -listallhardwareports; /sbin/ifconfig"
        case .find: return "/usr/bin/mdfind -name \(value)"
        case .open: return "/usr/bin/open \(value)"
        case .launch:
            if plan.argument.hasPrefix("/") {
                if plan.argument.lowercased().hasSuffix(".app") {
                    return """
                    app=\(value)
                    /usr/bin/open "$app" || exit $?
                    bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
                    if [ -n "$bundle_id" ]; then
                        for _ in 1 2 3 4 5; do
                            asn=$(/usr/bin/lsappinfo find bundleid="$bundle_id" 2>/dev/null | /usr/bin/sed -n '1s/:$//p')
                            if [ -n "$asn" ]; then
                                /usr/bin/lsappinfo info -only pid "$asn" 2>/dev/null || true
                                break
                            fi
                            /bin/sleep 0.3
                        done
                    fi
                    """
                }
                return "/usr/bin/open \(value)"
            }
            let looksLikeBundleID = plan.argument.contains(".") &&
                !plan.argument.lowercased().hasSuffix(".app") &&
                !plan.argument.contains(where: { $0.isWhitespace })
            return looksLikeBundleID ? "/usr/bin/open -b \(value) || /usr/bin/open -a \(value)" : "/usr/bin/open -a \(value)"
        case .createFolder: return "/bin/mkdir -p \(value)"
        case .quit:
            return appleScript("on run argv\n tell application id (item 1 of argv) to quit\nend run", argument: value)
        case .message:
            return appleScript("on run argv\n display notification (item 1 of argv) with title \"Remote Window\"\nend run", argument: value)
        case .logout:
            return appleScript("tell application \"System Events\" to log out")
        case .lock:
            return appleScript("tell application \"System Events\" to keystroke \"q\" using {control down, command down}")
        case .trash:
            return appleScript("on run argv\n set itemPath to POSIX file (item 1 of argv)\n tell application \"Finder\" to delete itemPath\nend run", argument: value)
        case .sleep: return "/usr/bin/pmset sleepnow"
        case .restart: return "/usr/bin/sudo -n /sbin/shutdown -r now"
        case .shutdown: return "/usr/bin/sudo -n /sbin/shutdown -h now"
        default: throw RemoteError(localized("该任务不使用 SSH 命令。"))
        }
    }

    private static func appleScript(_ script: String, argument: String? = nil) -> String {
        "/usr/bin/osascript -e " + shellQuoted(script) + (argument.map { " " + $0 } ?? "")
    }

    struct CommandResult {
        let code: Int32
        let output: String
    }

    static func process(_ executable: String, _ arguments: [String],
                        environment: [String: String]? = nil, timeout: Int = 900) async throws -> CommandResult {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-window-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("output")
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw RemoteError(localized("无法建立任务输出文件。")) }
        let output = try FileHandle(forUpdating: file)
        defer { try? output.close() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = output

        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let deadline = DispatchTime.now() + .seconds(timeout)
        let descriptor = output.fileDescriptor
        watchdog.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        watchdog.setEventHandler {
            guard child.isRunning else { return }
            var info = stat()
            if DispatchTime.now() >= deadline || (fstat(descriptor, &info) == 0 && info.st_size > 8_000_000) { child.terminate() }
        }
        watchdog.activate()
        defer { watchdog.cancel() }

        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let code: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                child.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                let aborted = cancelled.withLock { isCancelled -> Bool in
                    guard !isCancelled, !Task.isCancelled else {
                        isCancelled = true
                        return true
                    }
                    do {
                        try child.run()
                        return false
                    } catch {
                        continuation.resume(throwing: error)
                        return false
                    }
                }
                if aborted {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            cancelled.withLock { isCancelled in
                isCancelled = true
                if child.isRunning { child.terminate() }
            }
        }
        try Task.checkCancellation()
        try output.seek(toOffset: 0)
        let limit = 512_000
        let data = try output.read(upToCount: limit + 1) ?? Data()
        let text = String(decoding: data.prefix(limit), as: UTF8.self)
        return CommandResult(code: code, output: data.count > limit ? text + localized("\n（输出已截断）") : text)
    }
}
