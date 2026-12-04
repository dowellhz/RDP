import Darwin
import Foundation

enum SSHPairingCode {
    private static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Remote Window Host/ssh-pairing", isDirectory: true)
    }

    private static var file: URL { directory.appendingPathComponent("token") }

    static func publish(_ token: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw RemoteError(localized("自动配对目录无效。"))
        }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try Data(token.utf8).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func clear(_ token: String) {
        guard (try? String(contentsOf: file, encoding: .utf8)) == token else { return }
        try? FileManager.default.removeItem(at: file)
    }
}
