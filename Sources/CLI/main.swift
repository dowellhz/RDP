import AppKit
import Darwin

private let usage = """
Usage:
  rdp devices
  rdp sessions
  rdp windows DEVICE
  rdp desktop DEVICE [--observe] [--replace]
  rdp window DEVICE WINDOW_ID [--text] [--high] [--observe] [--replace]
  rdp status DEVICE
  rdp wait DEVICE [SECONDS]
  rdp screenshot DEVICE FILE.png [--session ID]
  rdp click DEVICE X Y [left|middle|right] [--session ID]
  rdp scroll DEVICE X Y STEPS [--session ID]
  rdp key DEVICE KEY [MODIFIER,MODIFIER] [--session ID]
  rdp text DEVICE [--session ID] < text.txt
  rdp clipboard-get DEVICE [--session ID]
  rdp clipboard-set DEVICE [--session ID] < text.txt
  rdp diagnose DEVICE
  rdp tasks DEVICE
  rdp report DEVICE check|inventory|software|usage|storage|network
  rdp upload DEVICE LOCAL_FILE REMOTE_DIR
  rdp download DEVICE REMOTE_FILE LOCAL_FILE
  rdp install DEVICE LOCAL_APP_OR_PKG
  rdp launch DEVICE APP_NAME_OR_PATH
  rdp close DEVICE

DEVICE is a saved device ID, exact hostname, or exact device name.
Commands output one JSON result. --replace allows switching an existing session.
Coordinates are pixels from the top-left of the received frame. Scroll up with
positive STEPS. --session binds an operation to the ID returned by status.
The desktop uses a saved Keychain login. Window commands use a trusted SSH key
or an active SSH login from Remote Window.
"""

private func parse(_ arguments: [String]) throws -> CLIRequest {
    let invalid = CLIError(code: "invalid_arguments", message: "Invalid arguments. Run rdp --help.")
    var args = arguments
    guard let raw = args.first, let command = CLIRequest.Command(rawValue: raw) else { throw invalid }
    var request = CLIRequest(command: command)
    if args.count >= 4, args[args.count - 2] == "--session" {
        guard [.screenshot, .click, .scroll, .key, .text, .clipboardGet, .clipboardSet].contains(command),
              let id = UUID(uuidString: args[args.count - 1]) else { throw invalid }
        request.sessionID = id
        args.removeLast(2)
    }
    if command == .devices || command == .sessions {
        guard args.count == 1 else { throw invalid }
        return request
    }
    guard args.count >= 2, !args[1].isEmpty, !args[1].hasPrefix("--") else { throw invalid }
    request.device = args[1]
    switch command {
    case .windows, .close, .status, .diagnose, .tasks, .clipboardGet:
        guard args.count == 2 else { throw invalid }
        return request
    case .text, .clipboardSet:
        guard args.count == 2 else { throw invalid }
        var data = Data()
        while data.count <= CLIInbox.textLimit {
            guard let bytes = try FileHandle.standardInput.read(upToCount: CLIInbox.textLimit + 1 - data.count),
                  !bytes.isEmpty else { break }
            data.append(bytes)
        }
        guard data.count <= CLIInbox.textLimit, let text = String(data: data, encoding: .utf8) else {
            throw CLIError(code: "invalid_arguments", message: "Provide UTF-8 text of at most 16 KiB on stdin.")
        }
        request.value = text
        return request
    case .screenshot, .report:
        guard args.count == 3, !args[2].isEmpty else { throw invalid }
        request.value = args[2]
        return request
    case .launch:
        guard args.count == 3, !args[2].isEmpty, !args[2].hasPrefix("-") else { throw invalid }
        request.value = args[2]
        return request
    case .install:
        guard args.count == 3, !args[2].isEmpty else { throw invalid }
        request.fileName = args[2]
        return request
    case .upload, .download:
        guard args.count == 4, !args[2].isEmpty, !args[3].isEmpty else { throw invalid }
        request.value = command == .upload ? args[3] : args[2]
        request.fileName = command == .upload ? args[2] : args[3]
        guard request.value?.hasPrefix("/") == true else { throw invalid }
        return request
    case .wait:
        guard args.count == 2 || args.count == 3,
              let seconds = Int(args.count == 3 ? args[2] : "15"), (1...60).contains(seconds) else { throw invalid }
        request.steps = seconds
        return request
    case .click, .scroll:
        guard args.count == 5 || (command == .click && args.count == 4),
              let x = UInt16(args[2]), let y = UInt16(args[3]) else { throw invalid }
        request.x = x
        request.y = y
        if command == .scroll {
            guard let count = Int(args[4]), (-32...32).contains(count), count != 0 else { throw invalid }
            request.steps = count
        } else {
            let button = args.count == 5 ? args[4] : "left"
            guard ["left", "middle", "right"].contains(button) else { throw invalid }
            request.value = button
        }
        return request
    case .key:
        guard args.count == 3 || args.count == 4, !args[2].isEmpty else { throw invalid }
        request.value = args[2]
        if args.count == 4 { request.modifiers = args[3].components(separatedBy: ",") }
        return request
    default: break
    }
    var flagIndex = 2
    if command == .window {
        guard args.count >= 3, let id = UInt32(args[2]), id > 0 else { throw invalid }
        request.window = id
        flagIndex = 3
    }
    let flags = Set(args.dropFirst(flagIndex))
    let allowed: Set<String> = command == .window ? ["--observe", "--replace", "--high", "--text"] : ["--observe", "--replace"]
    guard flags.count == args.count - flagIndex, flags.isSubset(of: allowed) else { throw invalid }
    request.observe = flags.contains("--observe")
    request.high = flags.contains("--high")
    request.text = flags.contains("--text")
    request.replace = flags.contains("--replace")
    return request
}

@MainActor
private func startViewer() async throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let companion = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let bundleID = "local.remotewindow.viewer"
    let workspace = NSWorkspace.shared
    let nearby = Bundle(url: companion)?.bundleIdentifier == bundleID ? companion : nil
    guard let url = nearby ?? workspace.urlForApplication(withBundleIdentifier: bundleID) else {
        throw CLIError(code: "app_not_found", message: "Install Remote Window or run its bundled rdp executable.")
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    do {
        _ = try await workspace.openApplication(at: url, configuration: configuration)
    } catch {
        throw CLIError(code: "app_launch_failed", message: "Open Remote Window manually, then retry. \(error.localizedDescription)")
    }
}

@MainActor
private func callViewer(_ pending: CLIRequest) async throws -> CLIReply {
    let directory = try CLIInbox.openDirectory()
    if try !CLIInbox.isServing(directory) {
        try await startViewer()
        for _ in 0..<30 {
            if try CLIInbox.isServing(directory) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard try CLIInbox.isServing(directory) else {
            throw CLIError(code: "cli_unavailable", message: "The running app is not serving the CLI. Quit and reopen the updated Remote Window.")
        }
    }
    var request = pending
    request.expires = min(pending.expires, Date().addingTimeInterval(pending.transfer == nil ? 35 : 120))
    let name = UUID().uuidString
    let outgoing = directory.appendingPathComponent(name + CLIInbox.requestSuffix)
    let incoming = directory.appendingPathComponent(name + CLIInbox.replySuffix)
    defer {
        try? FileManager.default.removeItem(at: outgoing)
        try? FileManager.default.removeItem(at: incoming)
    }
    try JSONEncoder().encode(request).write(to: outgoing, options: .atomic)
    while Date() < request.expires {
        do {
            return try JSONDecoder().decode(CLIReply.self, from: CLIInbox.read(incoming, limit: CLIInbox.replyLimit))
        } catch let error as POSIXError where error.code == .ENOENT {
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    throw CLIError(code: "timeout", message: "No response from Remote Window. Use rdp sessions to check connection state.")
}

@MainActor
private func execute(_ command: CLIRequest) async throws -> CLIReply {
    switch command.command {
    case .upload, .download, .install:
        return try await transferFile(command)
    case .wait:
        var request = CLIRequest(command: .status, device: command.device)
        let deadline = Date().addingTimeInterval(Double(command.steps ?? 15))
        while Date() < deadline {
            request.expires = deadline
            let reply = try await callViewer(request)
            guard reply.ok, let session = reply.session else { return reply }
            if session.state == "connected", session.width != nil { return reply }
            if session.state == "disconnected" {
                return .failure("disconnected", session.failure ?? "The remote session disconnected.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        return .failure("timeout", "No frame arrived before the deadline.")
    case .screenshot:
        guard let path = command.value else { return .failure("invalid_arguments", "A PNG output path is required.") }
        var request = command
        request.value = nil
        var reply = try await callViewer(request)
        guard reply.ok else { return reply }
        guard let image = reply.image else { return .failure("screenshot_unavailable", "No PNG frame was returned.") }
        let output = URL(fileURLWithPath: path)
        try image.write(to: output, options: .withoutOverwriting)
        reply.image = nil
        reply.savedTo = output.path
        return reply
    default:
        return try await callViewer(command)
    }
}

@MainActor
private func transferFile(_ command: CLIRequest) async throws -> CLIReply {
    guard let path = command.fileName else { return .failure("invalid_arguments", "A local file path is required.") }
    let file = URL(fileURLWithPath: path)
    let id = UUID()
    let directory = try CLIInbox.transferDirectory(id, create: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    var request = command
    request.transfer = id
    request.expires = Date().addingTimeInterval(120)
    request.fileName = nil
    if command.command == .upload {
        let source = file.resolvingSymlinksInPath()
        guard CLIInbox.regularFile(source) else { return .failure("invalid_transfer", "Choose a regular local file to upload.") }
        let name = file.lastPathComponent
        try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(name))
        request.fileName = name
        return try await callViewer(request)
    }
    if command.command == .install {
        let source = file.resolvingSymlinksInPath()
        let ext = source.pathExtension.lowercased()
        if ext == "app" {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  FileManager.default.fileExists(atPath: source.appendingPathComponent("Contents/Info.plist").path) else {
                return .failure("invalid_transfer", "Choose a valid .app bundle.")
            }
            let archive = directory.appendingPathComponent("payload.zip")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", source.path, archive.path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return .failure("invalid_transfer", "Could not package the application bundle.")
            }
            request.fileName = "payload.zip"
        } else if ext == "zip" || ext == "pkg" {
            guard CLIInbox.regularFile(source) else {
                return .failure("invalid_transfer", "Choose a regular .zip or .pkg file to install.")
            }
            let stagedName = "payload." + ext
            try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(stagedName))
            request.fileName = stagedName
        } else {
            return .failure("invalid_transfer", "Choose a .app bundle, .zip archive, or .pkg installer.")
        }
        return try await callViewer(request)
    }
    if FileManager.default.fileExists(atPath: file.path) {
        return .failure("file_exists", "The local output path already exists.")
    }
    var reply = try await callViewer(request)
    guard reply.ok else { return reply }
    let received = directory.appendingPathComponent("download")
    guard CLIInbox.regularFile(received) else { return .failure("invalid_transfer", "No regular file was downloaded.") }
    try FileManager.default.copyItem(at: received, to: file)
    reply.savedTo = file.path
    return reply
}

private func finish(_ reply: CLIReply, code: Int32) -> Never {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    do {
        let data = try encoder.encode(reply)
        FileHandle.standardOutput.write(data + Data([10]))
        exit(code)
    } catch {
        exit(1)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty || arguments == ["--help"] || arguments == ["-h"] {
    print(usage)
    exit(0)
}
Task { @MainActor in
    do {
        let reply = try await execute(parse(arguments))
        finish(reply, code: reply.ok ? 0 : 1)
    } catch let error as CocoaError where error.code == .fileWriteFileExists {
        finish(.failure("file_exists", "The local output path already exists."), code: 1)
    } catch let error as CLIError {
        finish(.failure(error.code, error.message), code: error.code == "invalid_arguments" ? 2 : 1)
    } catch {
        finish(.failure("cli_error", error.localizedDescription), code: 1)
    }
}
RunLoop.main.run()
