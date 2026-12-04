import Darwin
import Foundation

struct SSHAuthenticationRequired: LocalizedError {
    var errorDescription: String? { localized("SSH 登录已失效，请重新登录。") }
}

final class SSHTransport: SessionTransport, @unchecked Sendable {
    private let mac: ManagedMac
    private let login: SSHLogin
    private let child = Process()
    private let toRemote = Pipe()
    private let fromRemote = Pipe()
    private let errors = Pipe()
    private let reads = DispatchQueue(label: "remote-window.ssh.read")
    private let writes = DispatchQueue(label: "remote-window.ssh.write")
    private let lock = NSLock()
    private let stderrFinished = DispatchSemaphore(value: 0)
    private var stderr = Data()

    init(mac: ManagedMac, port: UInt16, login: SSHLogin) {
        self.mac = mac
        self.login = login
        child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        child.arguments = login.options + [
            "-T", "-p", String(mac.sshPort), "-W", "127.0.0.1:\(port)", "--", "\(mac.sshUser)@\(mac.host)"
        ]
        child.standardInput = toRemote
        child.standardOutput = fromRemote
        child.standardError = errors
    }

    func start() throws {
        let errorLog = errors.fileHandleForReading
        errorLog.readabilityHandler = { [weak self] reader in
            let bytes = reader.availableData
            if bytes.isEmpty {
                reader.readabilityHandler = nil
                self?.stderrFinished.signal()
                return
            }
            guard let self else { return }
            self.lock.withLock { self.stderr.append(bytes.prefix(max(0, 8096 - self.stderr.count))) }
        }
        _ = fcntl(toRemote.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try child.run()
    }

    func cancel() {
        guard child.isRunning else { return }
        child.terminate()
    }

    func sendInput(_ data: Data) {
        writes.async { [toRemote] in try? toRemote.fileHandleForWriting.write(contentsOf: data) }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            writes.async { [toRemote] in
                do {
                    try toRemote.fileHandleForWriting.write(contentsOf: data)
                    reply.resume()
                } catch { reply.resume(throwing: error) }
            }
        }
    }

    func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { reply in
            reads.async { [self] in
                do {
                    var bytes = Data()
                    while bytes.count < count {
                        let size = min(256 * 1024, count - bytes.count)
                        guard let next = try fromRemote.fileHandleForReading.read(upToCount: size), !next.isEmpty else {
                            // Let the stderr reader finish before deciding whether SSH needs a new login.
                            _ = stderrFinished.wait(timeout: .now() + .milliseconds(300))
                            let log = lock.withLock {
                                String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                            if log.contains(": Permission denied (") { throw SSHAuthenticationRequired() }
                            if let guidance = RemoteAdmin.sshFailureExplanation(mac, output: log) {
                                throw RemoteError(guidance)
                            }
                            throw RemoteError(log.isEmpty ? localized("SSH 通道已关闭。请检查远端 SSH 和共享服务。") : log)
                        }
                        bytes.append(next)
                    }
                    reply.resume(returning: bytes)
                } catch { reply.resume(throwing: error) }
            }
        }
    }
}
