import CommonCrypto
import CoreGraphics
import Foundation
import ImageIO
import OSLog

struct DesktopFrame {
    let image: CGImage
    let width: Int
    let height: Int
    var changedPixels: CGRect? = nil
}

enum RFBPointerShape {
    case hidden
    case image(CGImage, hotSpot: CGPoint)
}

enum WindowDiagnosticEvent: Equatable {
    case hostBuild(WindowBuildInfo)
    case probeReply(sequence: UInt32, inputsReceived: UInt64)
}

enum VNCConnectionMode: Int, CaseIterable {
    case standard
    case lowLatency

    var title: String {
        switch self {
        case .standard: return localized("标准")
        case .lowLatency: return localized("低延迟")
        }
    }
}

struct RFBDesktopLayout {
    let width: UInt16
    let height: UInt16
    let reason: UInt16
    let status: UInt16
    let screens: Data

    var supportsSingleScreenResize: Bool {
        screens.count == 16 && screens.number(4, as: UInt32.self) == 0 &&
            screens.number(8, as: UInt16.self) == width && screens.number(10, as: UInt16.self) == height
    }

    func resizeMessage(width: UInt16, height: UInt16) -> Data {
        var message = Data([251, 0])
        message.put(width)
        message.put(height)
        message.append(contentsOf: [1, 0])
        message.append(screens.prefix(8))
        message.put(width)
        message.put(height)
        message.append(screens.suffix(4))
        return message
    }
}

private struct Tile {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    func fits(width boundWidth: Int, height boundHeight: Int) -> Bool {
        width > 0 && height > 0 && x + width <= boundWidth && y + height <= boundHeight
    }
}

private final class FrameSnapshot {
    let bytes: UnsafeMutableRawPointer
    let size: Int

    init(size: Int) {
        self.size = size
        bytes = .allocate(byteCount: size, alignment: 64)
    }

    deinit { bytes.deallocate() }

    func provider() -> CGDataProvider? {
        let owner = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: bytes, size: size, releaseData: { info, _, _ in
            if let info { Unmanaged<FrameSnapshot>.fromOpaque(info).release() }
        }) else {
            owner.release()
            return nil
        }
        return provider
    }
}

private struct Framebuffer {
    var width = 0
    var height = 0
    var pixels = Data()
    private struct SnapshotSlot {
        var imageBytes: FrameSnapshot?
        var pending = CGRect.null
    }
    private var snapshots = [SnapshotSlot(), SnapshotSlot()]

    mutating func resize(width: Int, height: Int) throws {
        guard width > 0, height > 0, width * height <= 24_000_000 else {
            throw RemoteError(localized("远端桌面尺寸超出支持范围。"))
        }
        self.width = width
        self.height = height
        pixels = Data(count: width * height * 4)
        snapshots = [SnapshotSlot(), SnapshotSlot()]
    }

    mutating func write(_ bytes: Data, at tile: Tile) {
        if tile.x == 0 && tile.y == 0 && tile.width == width && tile.height == height {
            pixels = bytes
            return
        }
        let rowSize = tile.width * 4
        let stride = width * 4
        let origin = tile.y * stride + tile.x * 4
        pixels.withUnsafeMutableBytes { destination in
            bytes.withUnsafeBytes { source in
                if rowSize == stride {
                    destination.baseAddress!.advanced(by: origin).copyMemory(
                        from: source.baseAddress!, byteCount: rowSize * tile.height)
                    return
                }
                for row in 0..<tile.height {
                    let output = destination.baseAddress!.advanced(by: origin + row * stride)
                    let input = source.baseAddress!.advanced(by: row * rowSize)
                    output.copyMemory(from: input, byteCount: rowSize)
                }
            }
        }
    }

    mutating func fill(_ color: Data, at tile: Tile) {
        var row = Data(capacity: tile.width * 4)
        for _ in 0..<tile.width { row.append(color) }
        for y in tile.y..<(tile.y + tile.height) {
            let destination = (y * width + tile.x) * 4
            pixels.replaceSubrange(destination..<(destination + row.count), with: row)
        }
    }

    mutating func copy(x: Int, y: Int, to tile: Tile) throws {
        let source = Tile(x: x, y: y, width: tile.width, height: tile.height)
        guard source.fits(width: width, height: height) else {
            throw RemoteError(localized("远端发送了无效的拷贝区域。"))
        }
        let rowSize = tile.width * 4
        let stride = width * 4
        let firstRow = tile.y > y ? tile.height - 1 : 0
        let rowStep = tile.y > y ? -1 : 1
        pixels.withUnsafeMutableBytes { data in
            let base = data.baseAddress!
            if rowSize == stride {
                memmove(base.advanced(by: tile.y * stride), base.advanced(by: y * stride), rowSize * tile.height)
                return
            }
            for index in 0..<tile.height {
                let row = firstRow + index * rowStep
                let source = base.advanced(by: (y + row) * stride + x * 4)
                let destination = base.advanced(by: (tile.y + row) * stride + tile.x * 4)
                memmove(destination, source, rowSize)
            }
        }
    }

    mutating func frame(changedPixels: CGRect?, desktopDamage: CGRect?) throws -> DesktopFrame {
        let provider = desktopDamage.flatMap { snapshotProvider(damage: $0) } ?? CGDataProvider(data: pixels as CFData)
        guard let provider,
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw RemoteError(localized("无法绘制远端画面。"))
        }
        return DesktopFrame(image: image, width: width, height: height, changedPixels: changedPixels)
    }

    private mutating func snapshotProvider(damage: CGRect) -> CGDataProvider? {
        // Keep two reusable slots through 5K. If both images are still in use,
        // publish an independent snapshot and keep tracking each slot's damage.
        guard pixels.count <= 80 * 1024 * 1024 else { return nil }
        for index in snapshots.indices {
            snapshots[index].pending = snapshots[index].pending.union(damage)
        }
        guard let slot = snapshots.indices.first(where: {
            snapshots[$0].imageBytes == nil || isKnownUniquelyReferenced(&snapshots[$0].imageBytes)
        }) else { return nil }
        if snapshots[slot].imageBytes == nil {
            snapshots[slot].imageBytes = FrameSnapshot(size: pixels.count)
            snapshots[slot].pending = CGRect(x: 0, y: 0, width: width, height: height)
        }
        let snapshot = snapshots[slot].imageBytes!
        let region = snapshots[slot].pending
        let stride = width * 4
        let rowBytes = Int(region.width) * 4
        let origin = Int(region.minY) * stride + Int(region.minX) * 4
        pixels.withUnsafeBytes { bytes in
            if rowBytes == stride {
                snapshot.bytes.advanced(by: origin).copyMemory(
                    from: bytes.baseAddress!.advanced(by: origin), byteCount: rowBytes * Int(region.height))
                return
            }
            for row in 0..<Int(region.height) {
                let offset = origin + row * stride
                snapshot.bytes.advanced(by: offset).copyMemory(
                    from: bytes.baseAddress!.advanced(by: offset), byteCount: rowBytes)
            }
        }
        snapshots[slot].pending = .null
        return snapshot.provider()
    }
}

final class RFBClient {
    private let wire: any RFBTransport
    private let statistics: RFBStatistics?
    private let meter: RFBMeteredTransport?
    private var buffer = Framebuffer()
    private let zlib = RFBInflator()
    private let zrle = RFBInflator()
    private let encodingLog = Logger(subsystem: "local.remotewindow.viewer", category: "DesktopEncoding")
    private var seenEncodings = Set<Int32>()

    init(wire: any RFBTransport, statistics: RFBStatistics? = nil) {
        self.statistics = statistics
        meter = statistics == nil ? nil : RFBMeteredTransport(wire)
        self.wire = meter ?? wire
    }

    func run(password: String, username: String? = nil, windowHost: Bool, preferVideo: Bool = true, preferText: Bool = false,
             windowQuality: WindowCaptureQuality = .standard,
             mode: VNCConnectionMode = .standard,
             clipboard: (@MainActor (String) -> Void)? = nil,
             windowClipboardAvailable: (@MainActor () -> Void)? = nil,
             chatAvailable: (@MainActor () -> Void)? = nil, chatMessage: (@MainActor (String) -> Void)? = nil,
             pixelScrollAvailable: (@MainActor () -> Void)? = nil,
             windowDiagnostics: (@MainActor (WindowDiagnosticEvent) -> Void)? = nil,
             windowCodec: (@MainActor (String) -> Void)? = nil,
             desktopLayout: (@MainActor (RFBDesktopLayout) -> Void)? = nil,
             continuousUpdates: (@MainActor (Bool) -> Void)? = nil,
             pointerShape: (@MainActor (RFBPointerShape) -> Void)? = nil,
             connected: @MainActor (String) -> Void, frame: @MainActor (DesktopFrame) -> Void) async throws {
        let login = DesktopLogin(password: password, username: username)
        try login.validate()
        let wantsContinuous = !windowHost && mode == .lowLatency
        let name = try await handshake(login: login, windowHost: windowHost, preferVideo: preferVideo,
                                       preferText: preferText,
                                       wantsContinuous: wantsContinuous, wantsCursor: pointerShape != nil,
                                       wantsPixelScroll: pixelScrollAvailable != nil, wantsDiagnostics: windowDiagnostics != nil)
        await connected(name)
        try await requestUpdate(incremental: false)
        var decoder: H264Decoder?
        var awaitingJPEG = false
        var textStreaming = false
        var displayedCodec = ""
        var triedContinuous = false
        var receivingContinuous = false
        var needsFullDraw = true
        let videoLog = Logger(subsystem: "local.remotewindow.viewer", category: "WindowVideo")
        while !Task.isCancelled {
            defer { if let meter { statistics?.record(bytes: meter.receivedBytes) } }
            switch try await wire.byte() {
            case 0:
                // The server has started answering the previous request. Give it
                // the next one while this update is still arriving and decoding.
                if !windowHost && !receivingContinuous {
                    try await requestUpdate(incremental: true)
                }
                let started = meter.map { _ in DispatchTime.now().uptimeNanoseconds }
                let readBefore = meter?.readNanoseconds ?? 0
                let previousSize = (buffer.width, buffer.height)
                let change = try await update(desktopLayout: desktopLayout, pointerShape: pointerShape)
                if change.resized { needsFullDraw = true }
                let readTime = (meter?.readNanoseconds ?? 0) - readBefore
                let decodedAt = started.map { _ in DispatchTime.now().uptimeNanoseconds }
                if receivingContinuous && previousSize != (buffer.width, buffer.height) {
                    try await enableContinuousUpdates()
                }
                if windowHost {
                    if decoder == nil && !awaitingJPEG && !textStreaming {
                        try await requestUpdate(incremental: !change.resized)
                    }
                } else if change.resized {
                    try await requestUpdate(incremental: false)
                }
                if !change.changedPixels.isNull {
                    let imageStarted = decodedAt.map { _ in DispatchTime.now().uptimeNanoseconds }
                    let losslessWindow = textStreaming || change.lossless
                    let trackDamage = !windowHost || losslessWindow
                    let image = try buffer.frame(changedPixels: needsFullDraw || !trackDamage ? nil : change.changedPixels,
                                                 desktopDamage: trackDamage ? change.changedPixels : nil)
                    needsFullDraw = false
                    if let started, let decodedAt, let imageStarted {
                        let decoding = decodedAt - started
                        let snapshot = DispatchTime.now().uptimeNanoseconds - imageStarted
                        statistics?.recordFrame(processingNanoseconds: decoding - min(decoding, readTime) + snapshot)
                    }
                    if windowHost {
                        let codec = losslessWindow ? localized("文本 · 无损") : "Tight JPEG"
                        if displayedCodec != codec {
                            displayedCodec = codec
                            await windowCodec?(displayedCodec)
                        }
                    }
                    await frame(image)
                }
            case 150 where wantsContinuous:
                if !triedContinuous {
                    triedContinuous = true
                    try await enableContinuousUpdates()
                    receivingContinuous = true
                    await continuousUpdates?(true)
                } else if receivingContinuous {
                    receivingContinuous = false
                    await continuousUpdates?(false)
                    try await requestUpdate(incremental: true)
                }
            case windowVideoMessage where windowHost:
                switch try await wire.byte() {
                case 0:
                    decoder = nil
                    awaitingJPEG = false
                    textStreaming = false
                    try await requestUpdate(incremental: false)
                case windowTextStreamStarted where preferText:
                    textStreaming = true
                case 1:
                    let data = try await wire.readMessage(limit: WindowVideoFrame.maxPayload)
                    if awaitingJPEG { continue }
                    do {
                        let packet = try WindowVideoFrame(payload: data)
                        if decoder == nil { decoder = H264Decoder(quality: windowQuality) }
                        let started = DispatchTime.now().uptimeNanoseconds
                        if let decoded = try await decoder?.decode(packet) {
                            statistics?.recordFrame(processingNanoseconds: DispatchTime.now().uptimeNanoseconds - started)
                            if displayedCodec != "H.264" {
                                displayedCodec = "H.264"
                                await windowCodec?(displayedCodec)
                            }
                            await frame(decoded)
                        }
                    } catch {
                        videoLog.notice("Unable to decode H.264, requesting JPEG fallback: \(error.localizedDescription, privacy: .public)")
                        awaitingJPEG = true
                        try await wire.send(Data([windowVideoMessage, 0]))
                    }
                default: throw RemoteError(localized("远端发送了无效的窗口视频消息。"))
                }
            case 2:
                continue
            case 3:
                _ = try await wire.read(3)
                let content = try await wire.readMessage()
                if let text = String(data: content, encoding: .isoLatin1) { await clipboard?(text) }
            case windowChatMessage where windowHost:
                switch try await wire.byte() {
                case 0: await chatAvailable?()
                case 1:
                    let text = String(decoding: try await wire.readMessage(limit: 4096), as: UTF8.self)
                    await chatMessage?(text)
                default: throw RemoteError(localized("收到无效的聊天消息。"))
                }
            case windowScrollMessage where windowHost && pixelScrollAvailable != nil:
                await pixelScrollAvailable?()
            case windowDiagnosticsMessage where windowHost && windowDiagnostics != nil:
                switch try await wire.byte() {
                case 0:
                    let details = try JSONDecoder().decode(WindowBuildInfo.self, from: await wire.readMessage(limit: 1024))
                    await windowDiagnostics?(.hostBuild(details))
                case 1:
                    let reply = try await wire.read(12)
                    await windowDiagnostics?(.probeReply(sequence: reply.number(0, as: UInt32.self),
                                                         inputsReceived: reply.number(4, as: UInt64.self)))
                default: throw RemoteError(localized("收到无效的窗口诊断消息。"))
                }
            case windowClipboardMessage where windowHost:
                switch try await wire.byte() {
                case 0: await windowClipboardAvailable?()
                case 1:
                    let text = String(decoding: try await wire.readMessage(), as: UTF8.self)
                    await clipboard?(text)
                default: throw RemoteError(localized("收到无效的窗口剪贴板消息。"))
                }
            default:
                throw RemoteError(localized("远端服务器发送了不支持的 VNC 消息。"))
            }
        }
    }

    private func handshake(login: DesktopLogin, windowHost: Bool, preferVideo: Bool, preferText: Bool,
                           wantsContinuous: Bool, wantsCursor: Bool, wantsPixelScroll: Bool, wantsDiagnostics: Bool) async throws -> String {
        let banner = String(decoding: try await wire.read(12), as: UTF8.self)
        guard banner.hasPrefix("RFB 003."), let minor = Int(banner.dropFirst(8).prefix(3)), minor >= 3 else {
            throw RemoteError(localized("这个端口没有提供可识别的 VNC 服务。"))
        }
        let version = minor >= 8 ? 8 : (minor == 7 ? 7 : 3)
        try await wire.send(Data("RFB 003.00\(version)\n".utf8))

        let password = login.password
        let requestedType: UInt8 = windowHost ? 1 : login.username != nil ? 30 : password.isEmpty ? 1 : 2
        let unsupported = login.username != nil
            ? RemoteError(localized("远端未提供 Mac 账号认证。请检查「屏幕共享」是否已开启并允许该账号访问。"))
            : RemoteError(localized("远端未提供所选的 VNC 认证方式。请检查其屏幕共享设置。"))
        if version == 3 {
            let type = try await wire.read(4).number(as: UInt32.self)
            if type == 0 { throw try await serverError() }
            guard requestedType != 30, type == UInt32(requestedType) else { throw unsupported }
        } else {
            let count = Int(try await wire.byte())
            if count == 0 { throw try await serverError() }
            let supported = try await wire.read(count)
            guard supported.contains(requestedType) else { throw unsupported }
            try await wire.send(Data([requestedType]))
        }

        switch requestedType {
        case 2:
            let challenge = try await wire.read(16)
            try await wire.send(try vncResponse(challenge, password: password))
        case 30:
            do { try await sendARDLogin(login, on: wire) }
            catch {
                macLoginLog.error("Mac authentication stopped before sending credentials")
                throw error
            }
        default:
            break
        }
        if requestedType != 1 || version >= 8 {
            guard try await wire.read(4).number(as: UInt32.self) == 0 else {
                if requestedType == 30 {
                    macLoginLog.notice("The server declined Mac account login")
                    throw RemoteError(localized("Mac 账号登录失败。请核对账号、密码及远端屏幕共享权限。"))
                }
                if version >= 8 { throw try await serverError() }
                throw RemoteError(localized("VNC 密码验证失败。"))
            }
        }

        if requestedType == 30 { macLoginLog.notice("The server accepted Mac account login") }
        try await wire.send(Data([1]))
        let setup = try await wire.read(20)
        try buffer.resize(width: Int(setup.number(0, as: UInt16.self)), height: Int(setup.number(2, as: UInt16.self)))
        let name = String(decoding: try await wire.readMessage(), as: UTF8.self)
        var format = Data([0, 0, 0, 0])
        format.append(pixelFormat)
        try await wire.send(format)
        var encodings: [Int32] = windowHost ? [7, 0, -223, windowClipboardEncoding, windowChatEncoding] : [16, 6, 5, 1, 0, -308, -223]
        if windowHost && preferVideo { encodings.append(windowVideoEncoding) }
        if windowHost && preferText { encodings.append(contentsOf: [windowTextEncoding, 1, 6]) }
        if windowHost && wantsPixelScroll { encodings.append(windowScrollEncoding) }
        if windowHost && wantsDiagnostics { encodings.append(windowDiagnosticsEncoding) }
        if wantsContinuous { encodings.append(-313) }
        if wantsCursor && !windowHost { encodings.append(-239) }
        var enc = Data([2, 0])
        enc.put(UInt16(encodings.count))
        for type in encodings { enc.put(type) }
        try await wire.send(enc)
        return name
    }

    private func serverError() async throws -> RemoteError {
        let reason = String(decoding: try await wire.readMessage(), as: UTF8.self)
        return RemoteError(reason.isEmpty ? localized("远端拒绝了 VNC 连接。") : reason)
    }

    private func requestUpdate(incremental: Bool) async throws {
        var message = Data([3, incremental ? 1 : 0, 0, 0, 0, 0])
        message.put(UInt16(buffer.width))
        message.put(UInt16(buffer.height))
        try await wire.send(message)
    }

    private func enableContinuousUpdates() async throws {
        var message = Data([150, 1, 0, 0, 0, 0])
        message.put(UInt16(buffer.width))
        message.put(UInt16(buffer.height))
        try await wire.send(message)
    }

    private func update(desktopLayout: (@MainActor (RFBDesktopLayout) -> Void)?,
                        pointerShape: (@MainActor (RFBPointerShape) -> Void)?) async throws -> (changedPixels: CGRect, resized: Bool, lossless: Bool) {
        let count = Int(try await wire.read(3).number(1, as: UInt16.self))
        var changedPixels = CGRect.null
        var resized = false
        var lossless = false
        for _ in 0..<count {
            let header = try await wire.read(12)
            let tile = Tile(x: Int(header.number(0, as: UInt16.self)), y: Int(header.number(2, as: UInt16.self)),
                        width: Int(header.number(4, as: UInt16.self)), height: Int(header.number(6, as: UInt16.self)))
            let encoding = header.number(8, as: Int32.self)
            if encoding == -239 {
                let shape = try await readPointerShape(tile)
                await pointerShape?(shape)
                continue
            }
            if encoding == -308 {
                let screenCount = Int(try await wire.read(4).byte(0))
                let layout = RFBDesktopLayout(width: UInt16(tile.width), height: UInt16(tile.height),
                                              reason: UInt16(tile.x), status: UInt16(tile.y),
                                              screens: try await wire.read(screenCount * 16))
                if (layout.reason != 1 || layout.status == 0) &&
                    (tile.width != buffer.width || tile.height != buffer.height) {
                    try buffer.resize(width: tile.width, height: tile.height)
                    changedPixels = .null
                    resized = true
                }
                await desktopLayout?(layout)
                continue
            }
            if encoding == -223 {
                try buffer.resize(width: tile.width, height: tile.height)
                changedPixels = .null
                resized = true
                continue
            }
            guard tile.fits(width: buffer.width, height: buffer.height) else {
                throw RemoteError(localized("远端发送了超出画面范围的区域。"))
            }
            if seenEncodings.insert(encoding).inserted {
                encodingLog.notice("Received RFB rectangle encoding \(encoding, privacy: .public)")
                statistics?.record(encoding: encoding)
            }
            switch encoding {
            case 0:
                let data = try await wire.read(tile.width * tile.height * 4)
                buffer.write(data, at: tile)
                lossless = true
            case 1:
                let source = try await wire.read(4)
                try buffer.copy(x: Int(source.number(0, as: UInt16.self)),
                                y: Int(source.number(2, as: UInt16.self)), to: tile)
                lossless = true
            case 5:
                try await hextile(tile)
                lossless = true
            case 6:
                let compressed = try await wire.readMessage(limit: 100 * 1024 * 1024)
                let expected = tile.width * tile.height * 4
                let data = try zlib.decompress(compressed, exactSize: expected)
                buffer.write(data, at: tile)
                lossless = true
            case 7:
                try await jpeg(tile)
            case 16:
                try await readZRLE(tile)
                lossless = true
            default:
                throw RemoteError(localized("远端使用了不支持的 VNC 编码 (%1$@)。", String(describing: encoding)))
            }
            changedPixels = changedPixels.union(tile.rect)
        }
        return (changedPixels, resized, lossless)
    }

    private func readPointerShape(_ tile: Tile) async throws -> RFBPointerShape {
        guard tile.width > 0, tile.height > 0 else { return .hidden }
        guard tile.width <= 512, tile.height <= 512, tile.x < tile.width, tile.y < tile.height else {
            throw RemoteError(localized("远端光标的尺寸或热点无效。"))
        }
        let maskStride = (tile.width + 7) / 8
        var pixels = try await wire.read(tile.width * tile.height * 4)
        let mask = try await wire.read(maskStride * tile.height)
        pixels.withUnsafeMutableBytes { (data: UnsafeMutableRawBufferPointer) in
            for y in 0..<tile.height {
                for x in 0..<tile.width {
                    let index = (y * tile.width + x) * 4
                    let visible = mask.byte(y * maskStride + x / 8) & (0x80 >> (x % 8)) != 0
                    if visible {
                        data[index + 3] = 255
                    } else {
                        for channel in 0..<4 { data[index + channel] = 0 }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: tile.width, height: tile.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: tile.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw RemoteError(localized("无法绘制远端光标。"))
        }
        return .image(image, hotSpot: CGPoint(x: tile.x, y: tile.y))
    }

    private func readZRLE(_ area: Tile) async throws {
        let columns = (area.width + 63) / 64
        let rows = (area.height + 63) / 64
        let maximum = area.width * area.height * 4 + columns * rows * 382
        let compressed = try await wire.readMessage(limit: 110 * 1024 * 1024)
        let decoded = try zrle.decompress(compressed, maximum: maximum)
        var tiles = ZRLETiles(bytes: decoded)
        for y in stride(from: area.y, to: area.y + area.height, by: 64) {
            for x in stride(from: area.x, to: area.x + area.width, by: 64) {
                let tile = Tile(x: x, y: y, width: min(64, area.x + area.width - x),
                                height: min(64, area.y + area.height - y))
                buffer.write(try tiles.tile(width: tile.width, height: tile.height), at: tile)
            }
        }
        try tiles.finish()
    }

    private func hextile(_ area: Tile) async throws {
        var background = Data(repeating: 0, count: 4)
        var foreground = background
        for y in stride(from: area.y, to: area.y + area.height, by: 16) {
            for x in stride(from: area.x, to: area.x + area.width, by: 16) {
                let tile = Tile(x: x, y: y, width: min(16, area.x + area.width - x),
                                height: min(16, area.y + area.height - y))
                let flags = try await wire.byte()
                if flags & 1 != 0 {
                    let data = try await wire.read(tile.width * tile.height * 4)
                    buffer.write(data, at: tile)
                    continue
                }
                if flags & 2 != 0 { background = try await wire.read(4) }
                if flags & 4 != 0 { foreground = try await wire.read(4) }
                buffer.fill(background, at: tile)
                if flags & 8 == 0 { continue }
                let count = Int(try await wire.byte())
                let colored = flags & 16 != 0
                for _ in 0..<count {
                    let color = colored ? try await wire.read(4) : foreground
                    let position = try await wire.byte()
                    let size = try await wire.byte()
                    let sub = Tile(x: Int(position >> 4), y: Int(position & 15),
                                   width: Int(size >> 4) + 1, height: Int(size & 15) + 1)
                    guard sub.fits(width: tile.width, height: tile.height) else {
                        throw RemoteError(localized("远端发送了无效的 Hextile 区域。"))
                    }
                    buffer.fill(color, at: Tile(x: x + sub.x, y: y + sub.y, width: sub.width, height: sub.height))
                }
            }
        }
    }

    private func jpeg(_ tile: Tile) async throws {
        guard try await wire.byte() >> 4 == 9 else { throw RemoteError(localized("收到不支持的 Tight 编码。")) }
        let first = try await wire.byte()
        var length = Int(first & 127)
        if first & 128 != 0 {
            let second = try await wire.byte()
            length |= Int(second & 127) << 7
            if second & 128 != 0 { length |= Int(try await wire.byte()) << 14 }
        }
        let data = try await wire.read(length)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == tile.width,
              properties[kCGImagePropertyPixelHeight] as? Int == tile.height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: tile.width, height: tile.height, bitsPerComponent: 8,
                bytesPerRow: tile.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
              let bytes = context.data else { throw RemoteError(localized("无法解码远端窗口画面。")) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: tile.width, height: tile.height))
        buffer.write(Data(bytes: bytes, count: tile.width * tile.height * 4), at: tile)
    }
}

private func vncResponse(_ challenge: Data, password: String) throws -> Data {
    var key = [UInt8](repeating: 0, count: 8)
    for (index, byte) in password.utf8.prefix(8).enumerated() {
        key[index] = (0..<8).reduce(0) { ($0 << 1) | ((byte >> $1) & 1) }
    }
    var response = Data(count: 16)
    var written = 0
    let status = response.withUnsafeMutableBytes { output in
        challenge.withUnsafeBytes { input in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
                    key, key.count, nil, input.baseAddress, 16, output.baseAddress, 16, &written)
        }
    }
    guard status == kCCSuccess, written == 16 else { throw RemoteError(localized("无法生成 VNC 认证响应。")) }
    return response
}
