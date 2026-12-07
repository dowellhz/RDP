import AppKit
import Foundation
import ApplicationServices
import Network
import OSLog

@MainActor
final class WindowServer {
    private let token: String
    private var listener: NWListener?
    private var sessions: [UUID: Wire] = [:]
    private let queue = DispatchQueue(label: "remote-window.listener")

    init(token: String) { self.token = token }

    func start(onState: @escaping (NWListener.State) -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 5901)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { state in Task { @MainActor in onState(state) } }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.listener != nil, self.sessions.count < 16 else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for wire in sessions.values { wire.cancel() }
        sessions.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        let wire = Wire(connection)
        sessions[id] = wire
        wire.start()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { wire.cancel() }
        }
        Task {
            defer {
                timeout.cancel()
                wire.cancel()
                sessions[id] = nil
            }
            let request: HostRequest
            do {
                request = try JSONDecoder().decode(HostRequest.self, from: await wire.readMessage(limit: 4096))
                guard request.token == token else { throw RemoteError(hostPairingRejected) }
            } catch {
                try? await sendError(error, wire: wire)
                return
            }
            timeout.cancel()
            let target: WindowCapture
            let name: String
            let settings = request.video ?? WindowVideoSettings()
            do {
                try settings.validate()
                let windows = try await shareableWindows()
                guard let windowID = request.window else {
                    let list = windows.map(windowInfo).sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
                    try await wire.send(Data([0]))
                    let console = CGSessionCopyCurrentDictionary() as? [String: Any]
                    let locked = console?["CGSSessionScreenIsLocked"] as? Bool ??
                        ((console?[kCGSessionOnConsoleKey as String] as? Bool) == true ? false : nil)
                    try await wire.sendJSON(WindowList(windows: list, control: AXIsProcessTrusted(),
                                                       videoSettingsAvailable: true, highResolutionAvailable: true,
                                                       screenLocked: locked))
                    return
                }
                guard let window = windows.first(where: {
                    $0.windowID == windowID &&
                    (request.ownerPID == nil || $0.owningApplication?.processID == request.ownerPID)
                }) else {
                    throw RemoteError(localized("所选窗口已离开当前桌面，请重新获取列表。"))
                }
                target = WindowCapture(target: window, quality: settings.quality)
                name = windowInfo(window).label
            } catch {
                try? await sendError(error, wire: wire)
                return
            }

            defer { target.input.release() }
            let first: CapturedWindow
            do { first = try await target.nextFrame() }
            catch {
                try? await sendError(error, wire: wire)
                return
            }
            do {
                try await wire.send(Data([0]))
                try await serveRFB(wire, target: target, name: name, first: first, settings: settings)
            } catch {
                // The viewer detects end of stream and can reconnect to a newly selected window.
            }
        }
    }

    private func sendError(_ error: Error, wire: Wire) async throws {
        try await wire.send(Data([1]))
        try await wire.sendMessage(Data(error.localizedDescription.utf8))
    }

    private func serveRFB(_ wire: Wire, target: WindowCapture, name: String, first: CapturedWindow,
                          settings: WindowVideoSettings) async throws {
        try await wire.send(rfbVersion)
        guard try await wire.read(12) == rfbVersion else { throw RemoteError(localized("需要 RFB 3.8。")) }
        try await wire.send(Data([1, 1]))
        guard try await wire.byte() == 1 else { throw RemoteError(localized("远端不支持配对后的 VNC 会话。")) }
        try await wire.send(Data(repeating: 0, count: 4))
        _ = try await wire.byte()
        var width = first.width
        var height = first.height
        var initMessage = Data()
        initMessage.put(UInt16(width))
        initMessage.put(UInt16(height))
        initMessage.append(pixelFormat)
        let title = Data(name.utf8)
        initMessage.put(UInt32(title.count))
        initMessage.append(title)
        try await wire.send(initMessage)

        var frame: CapturedWindow? = first
        var lastFrame = Date.distantPast
        var canResize = false
        var canJPEG = false
        var canClipboard = false
        var canChat = false
        var canVideo = false
        var triedVideo = false
        var videoTask: Task<Void, Never>?
        let videoLog = Logger(subsystem: "local.remotewindow.host", category: "WindowVideo")
        var chat: SessionChat?
        defer {
            videoTask?.cancel()
            chat?.disconnect()
        }
        while true {
            switch try await wire.byte() {
            case 0:
                guard try await wire.read(19).suffix(16) == pixelFormat else {
                    throw RemoteError(localized("不支持此 VNC 像素格式。"))
                }
            case 2:
                let count = Int(try await wire.read(3).number(1, as: UInt16.self))
                guard count <= 128 else { throw RemoteError(localized("VNC 编码列表过长。")) }
                let payload = try await wire.read(count * 4)
                let encodings = (0..<count).map { payload.number($0 * 4, as: Int32.self) }
                canJPEG = encodings.contains(7)
                canVideo = settings.useH264 && encodings.contains(windowVideoEncoding)
                canResize = encodings.contains(-223)
                if !canClipboard && encodings.contains(windowClipboardEncoding) {
                    try await wire.send(Data([windowClipboardMessage, 0]))
                }
                canClipboard = encodings.contains(windowClipboardEncoding)
                if !canChat && encodings.contains(windowChatEncoding) {
                    try await wire.send(Data([windowChatMessage, 0]))
                }
                canChat = encodings.contains(windowChatEncoding)
            case 3:
                _ = try await wire.read(9)
                if videoTask != nil { continue }
                if canVideo && !triedVideo {
                    triedVideo = true
                    frame = nil
                    videoTask = Task {
                        do {
                            try await streamWindowVideo(target, bitrateKbps: settings.bitrateKbps, to: wire)
                        } catch {
                            guard !Task.isCancelled else { return }
                            videoLog.notice("H.264 fallback: \(error.localizedDescription, privacy: .public)")
                            videoTask = nil
                            do { try await wire.send(Data([windowVideoMessage, 0])) }
                            catch { wire.cancel() }
                        }
                    }
                    continue
                }
                guard canJPEG else { throw RemoteError(localized("需要支持 Tight JPEG 的 VNC 客户端。")) }
                let wait = 0.13 - Date().timeIntervalSince(lastFrame)
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
                let capture: CapturedWindow
                if let frame { capture = frame }
                else { capture = try await target.nextFrame() }
                if width != capture.width || height != capture.height {
                    guard canResize else { throw RemoteError(localized("客户端不支持窗口尺寸变化。")) }
                    width = capture.width
                    height = capture.height
                    try await wire.send(updateHeader(width: width, height: height, encoding: -223))
                    frame = capture
                    continue
                }
                let jpeg = try capture.jpeg()
                var update = updateHeader(width: width, height: height, encoding: 7)
                update.append(0x90)
                appendCompactLength(jpeg.count, to: &update)
                update.append(jpeg)
                try await wire.send(update)
                frame = nil
                lastFrame = Date()
            case 4:
                let message = try await wire.read(7)
                target.input.key(symbol: message.number(3, as: UInt32.self), down: message.byte(0) != 0)
            case 5:
                let message = try await wire.read(5)
                target.input.pointer(mask: message.byte(0), x: Int(message.number(1, as: UInt16.self)),
                                     y: Int(message.number(3, as: UInt16.self)))
            case windowVideoMessage where canVideo:
                guard try await wire.byte() == 0 else { throw RemoteError(localized("无效的视频切换消息。")) }
                if let task = videoTask {
                    task.cancel()
                    await task.value
                    videoTask = nil
                }
                try await wire.send(Data([windowVideoMessage, 0]))
            case windowChatMessage where canChat:
                guard try await wire.byte() == 1 else { throw RemoteError(localized("无效的聊天消息。")) }
                let text = String(decoding: try await wire.readMessage(limit: 4096), as: UTF8.self)
                if chat == nil {
                    chat = SessionChat(peer: localized("远程客户端")) { [weak wire] in wire?.sendInput($0) }
                }
                chat?.received(text)
            case windowClipboardMessage where canClipboard:
                switch try await wire.byte() {
                case 0:
                    let pasteboard = NSPasteboard.general.string(forType: .string) ?? ""
                    let data = Data(pasteboard.utf8)
                    var message = Data([windowClipboardMessage, 1])
                    let copy = data.count <= 1_048_576 ? data : Data()
                    message.put(UInt32(copy.count))
                    message.append(copy)
                    try await wire.send(message)
                case 1:
                    let data = try await wire.readMessage()
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw RemoteError(localized("剪贴板需要有效的 UTF-8 数据。"))
                    }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                default:
                    throw RemoteError(localized("收到无效的窗口剪贴板操作。"))
                }
            default:
                throw RemoteError(localized("收到不支持的 VNC 输入消息。"))
            }
        }
    }

    private func updateHeader(width: Int, height: Int, encoding: Int32) -> Data {
        var message = Data([0, 0, 0, 1, 0, 0, 0, 0])
        message.put(UInt16(width))
        message.put(UInt16(height))
        message.put(encoding)
        return message
    }

    private func appendCompactLength(_ length: Int, to message: inout Data) {
        message.append(UInt8(length & 127) | (length > 127 ? 128 : 0))
        if length > 127 {
            message.append(UInt8((length >> 7) & 127) | (length > 16_383 ? 128 : 0))
        }
        if length > 16_383 { message.append(UInt8(length >> 14)) }
    }
}
