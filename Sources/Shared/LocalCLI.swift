import Darwin
import Foundation

struct CLIRequest: Codable {
    enum Command: String, Codable {
        case devices, sessions, windows, desktop, window, close, status, wait, screenshot
        case click, scroll, key, text, diagnose, tasks, report, upload, download, install, launch
        case clipboardGet = "clipboard-get"
        case clipboardSet = "clipboard-set"
    }

    let command: Command
    var device: String?
    var window: UInt32?
    var observe: Bool?
    var high: Bool?
    var text: Bool?
    var replace: Bool?
    var x: UInt16?
    var y: UInt16?
    var steps: Int?
    var value: String?
    var modifiers: [String]?
    var sessionID: UUID?
    var transfer: UUID?
    var fileName: String?
    var expires: Date = Date().addingTimeInterval(35)
}

struct CLIDevice: Codable {
    let id: UUID
    let name: String
    let host: String
    let port: UInt16
    let sshConfigured: Bool
}

struct CLIWindow: Codable {
    let id: UInt32
    let app: String
    let title: String
}

struct CLISession: Codable {
    let host: String
    let mode: String
    let state: String
    let observing: Bool
    let title: String
    var window: UInt32?
    var width: Int?
    var height: Int?
    var codec: String?
    var quality: String?
    var textMode: Bool?
    var id: UUID?
    var failure: String?
    var frameAt: Double?
}

struct CLIPort: Codable {
    let service: String
    let port: UInt16
    let reachable: Bool
    let detail: String
}

struct CLITask: Codable {
    let id: UUID
    let action: String
    let state: String
    let scheduledAt: Int64
    var succeeded: Bool?
}

struct CLIError: LocalizedError, Codable {
    let code: String
    let message: String
    var errorDescription: String? { message }
}

struct CLIReply: Codable {
    var ok = true
    var error: CLIError?
    var devices: [CLIDevice]?
    var sessions: [CLISession]?
    var windows: [CLIWindow]?
    var session: CLISession?
    var control: Bool?
    var highResolution: Bool?
    var closed: Bool?
    var screenLocked: Bool?
    var diagnostics: [CLIPort]?
    var tasks: [CLITask]?
    var text: String?
    var sent: Bool?
    var savedTo: String?
    var image: Data?

    static func failure(_ code: String, _ message: String) -> Self {
        Self(ok: false, error: CLIError(code: code, message: message))
    }
}

enum CLIInbox {
    static let requestSuffix = ".request"
    static let replySuffix = ".reply"
    static let textLimit = 16 * 1024
    static let requestLimit = 128 * 1024
    static let replyLimit = 48 * 1024 * 1024

    static func transferDirectory(_ id: UUID, create: Bool = false) throws -> URL {
        let url = try openDirectory().appendingPathComponent(id.uuidString + ".transfer", isDirectory: true)
        if create, mkdir(url.path, 0o700) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_mode & 0o777 == 0o700 else {
            throw CLIError(code: "invalid_transfer", message: "The local file transfer directory is invalid.")
        }
        return url
    }

    static func regularFile(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
    }

    static func openDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: "/private/tmp/remote-window-\(getuid())-cli", isDirectory: true)
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.EACCES) }
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0,
              metadata.st_uid == getuid(), metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_mode & 0o777 == 0o700 else {
            throw CLIError(code: "unsafe_inbox", message: "The local Remote Window CLI directory is not private.")
        }
        return directory
    }

    static func lock(_ directory: URL) throws -> Int32 {
        let fd = Darwin.open(directory.appendingPathComponent("server.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return fd
    }

    static func isServing(_ directory: URL) throws -> Bool {
        let fd = try lock(directory)
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return true
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= limit else {
            throw CLIError(code: "invalid_message", message: "Invalid local CLI message.")
        }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CLIError(code: "invalid_message", message: "Local CLI message is too large.") }
        return data
    }
}
