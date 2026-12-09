import Foundation
import Network

struct RemoteError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct RemoteWindow: Codable {
    let id: UInt32
    let app: String
    let title: String
    var ownerPID: Int32?

    var label: String { title.isEmpty ? app : "\(app) — \(title)" }
}

struct WindowList: Codable {
    let windows: [RemoteWindow]
    let control: Bool
    var videoSettingsAvailable: Bool?
    var highResolutionAvailable: Bool?
    var screenLocked: Bool?
}

struct HostRequest: Codable {
    let token: String
    var window: UInt32?
    var video: WindowVideoSettings?
    var ownerPID: Int32?
}

let hostPairingRejected = "配对码不正确，请从远端辅助程序重新复制。"

extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func number<T: FixedWidthInteger>(_ offset: Int = 0, as: T.Type = T.self) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    func byte(_ offset: Int) -> UInt8 { self[startIndex + offset] }
}

protocol RFBTransport {
    func read(_ count: Int) async throws -> Data
    func send(_ data: Data) async throws
}

extension RFBTransport {
    func byte() async throws -> UInt8 { try await read(1).byte(0) }

    func readMessage(limit: Int = 1_048_576) async throws -> Data {
        let size = Int(try await read(4).number(as: UInt32.self))
        guard size <= limit else { throw RemoteError(localized("收到的消息过大。")) }
        return try await read(size)
    }

    func sendMessage(_ payload: Data) async throws {
        var message = Data()
        message.put(UInt32(payload.count))
        message.append(payload)
        try await send(message)
    }

    func sendJSON<T: Encodable>(_ value: T) async throws {
        try await sendMessage(JSONEncoder().encode(value))
    }
}

protocol SessionTransport: RFBTransport {
    func start() throws
    func cancel()
    func sendInput(_ data: Data)
}

// Each connection has a single reader, including across handshake and frame updates.
final class RFBReadBuffer {
    private var bytes = Data()
    private var offset = 0

    func read(_ count: Int, receive: (Int) async throws -> Data) async throws -> Data {
        guard count != 0 else { return Data() }
        while bytes.count - offset < count {
            if offset > 0 {
                bytes = bytes.subdata(in: (bytes.startIndex + offset)..<bytes.endIndex)
                offset = 0
            }
            let chunk = try await receive(min(count - bytes.count, 256 * 1024))
            if bytes.isEmpty {
                bytes = chunk
            } else {
                bytes.append(chunk)
            }
        }
        if offset == 0 && bytes.startIndex == 0 && bytes.count == count {
            let result = bytes
            bytes = Data()
            return result
        }
        let start = bytes.startIndex + offset
        offset += count
        return bytes.subdata(in: start..<(start + count))
    }
}

final class Wire: SessionTransport, @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "remote-window.network")
    private let reader = RFBReadBuffer()

    init(_ connection: NWConnection) { self.connection = connection }

    convenience init(host: String, port: UInt16, keepAlive: Bool = false) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        if keepAlive {
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3
        }
        let parameters = NWParameters(tls: nil, tcp: tcp)
        self.init(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters))
    }

    func start() { connection.start(queue: queue) }
    func cancel() { connection.cancel() }

    func sendInput(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { result.resume(throwing: error) }
                else { result.resume() }
            })
        }
    }

    func read(_ count: Int) async throws -> Data {
        try await reader.read(count) { minimum in
            try await withCheckedThrowingContinuation { result in
                connection.receive(minimumIncompleteLength: minimum, maximumLength: max(minimum, 32 * 1024)) {
                    data, _, _, error in
                    if let error { result.resume(throwing: error) }
                    else if let data, !data.isEmpty { result.resume(returning: data) }
                    else { result.resume(throwing: RemoteError(localized("连接已关闭。"))) }
                }
            }
        }
    }
}

let pixelFormat = Data([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
let windowClipboardEncoding: Int32 = -50_100
let windowClipboardMessage: UInt8 = 249
let windowChatEncoding: Int32 = -50_101
let windowChatMessage: UInt8 = 248
let windowScrollEncoding: Int32 = -50_103
let windowScrollMessage: UInt8 = 246
let windowDiagnosticsEncoding: Int32 = -50_104
let windowDiagnosticsMessage: UInt8 = 245
let rfbVersion = Data("RFB 003.008\n".utf8)

enum WindowHostStatus: UInt8 {
    case ready
    case rejected
    case temporarilyUnavailable
}

struct WindowHostRejection: LocalizedError {
    let message: String
    let status: WindowHostStatus?
    var isTemporary: Bool { status == .temporarilyUnavailable }
    var errorDescription: String? { localized(message) }
}

func readHostStatus(_ wire: any RFBTransport) async throws {
    let status = WindowHostStatus(rawValue: try await wire.byte())
    if status != .ready {
        throw WindowHostRejection(message: String(decoding: try await wire.readMessage(), as: UTF8.self), status: status)
    }
}

struct WindowBuildInfo: Codable, Equatable {
    let version: String
    let build: String
    let buildID: String?

    static var current: Self {
        let bundle = Bundle.main
        return Self(version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—",
                    build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—",
                    buildID: bundle.object(forInfoDictionaryKey: "RemoteWindowBuildID") as? String)
    }

    var displayValue: String {
        buildID.map { "\(version) (\(build), \($0))" } ?? "\(version) (\(build))"
    }
}

func windowDiagnosticProbe(_ sequence: UInt32) -> Data {
    var message = Data([windowDiagnosticsMessage, 1])
    message.put(sequence)
    return message
}

func keyMessage(_ symbol: UInt32, down: Bool) -> Data {
    var result = Data([4, down ? 1 : 0, 0, 0])
    result.put(symbol)
    return result
}

func pointerMessage(_ mask: UInt8, x: UInt16, y: UInt16) -> Data {
    var result = Data([5, mask])
    result.put(x)
    result.put(y)
    return result
}

func pixelScrollMessage(x: UInt16, y: UInt16, deltaX: Int16, deltaY: Int16) -> Data {
    var result = Data([windowScrollMessage])
    result.put(x)
    result.put(y)
    result.put(deltaX)
    result.put(deltaY)
    return result
}
