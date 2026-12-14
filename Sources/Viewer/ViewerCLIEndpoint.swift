import Darwin
import Foundation

@MainActor
final class ViewerCLIEndpoint {
    private let directory: URL
    private let ownership: Int32
    private let watch: DispatchSourceFileSystemObject
    private let handle: (CLIRequest) async -> CLIReply
    private var activeRequests = 0
    private let maxConcurrentRequests = 16

    init(handle: @escaping (CLIRequest) async -> CLIReply) throws {
        directory = try CLIInbox.openDirectory()
        ownership = try CLIInbox.lock(directory)
        guard flock(ownership, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(ownership)
            throw CLIError(code: "cli_in_use", message: "Another Remote Window instance owns the CLI.")
        }
        let fd = Darwin.open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else {
            Darwin.close(ownership)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.handle = handle
        watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        watch.setCancelHandler { Darwin.close(fd) }
        watch.setEventHandler { [weak self] in self?.receive() }
        watch.resume()
        receive()
    }

    deinit {
        watch.cancel()
        Darwin.close(ownership)
    }

    private func receive() {
        guard activeRequests < maxConcurrentRequests,
              let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let pending = files.filter {
            $0.hasSuffix(CLIInbox.requestSuffix) &&
            UUID(uuidString: String($0.dropLast(CLIInbox.requestSuffix.count))) != nil
        }.sorted { lhs, rhs in
            let left = (try? directory.appendingPathComponent(lhs).resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let right = (try? directory.appendingPathComponent(rhs).resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return left < right
        }
        for name in pending {
            guard activeRequests < maxConcurrentRequests else { return }
            let file = directory.appendingPathComponent(name)
            let reply = file.deletingPathExtension().appendingPathExtension("reply")
            let data = try? CLIInbox.read(file, limit: CLIInbox.requestLimit)
            guard unlink(file.path) == 0 else { continue }
            guard let data, let request = try? JSONDecoder().decode(CLIRequest.self, from: data),
                  request.expires > Date(), request.expires.timeIntervalSinceNow <= 125 else { continue }
            activeRequests += 1
            Task {
                defer {
                    activeRequests -= 1
                    receive()
                }
                let response = await handle(request)
                guard request.expires > Date() else { return }
                try? JSONEncoder().encode(response).write(to: reply, options: .atomic)
            }
        }
    }
}
