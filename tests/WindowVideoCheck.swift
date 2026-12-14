import CoreGraphics
import CoreMedia
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

@main
struct WindowVideoCheck {
    static func main() async throws {
        try await checkDesktopUpdates()
        try await checkDesktopRequestTiming()
        try await checkWindowScrollNegotiation()
        try await checkWindowDiagnostics()
        try await checkTextStream()
        if CommandLine.arguments.dropFirst().first == "--desktop-only" { return }
        let width = 960
        let height = 540
        let count = 120
        let fps: Int32 = 30
        let encoder = try H264Encoder(width: width, height: height)
        let decoder = H264Decoder()
        let source = try imageBuffer(width: width, height: height)
        var raw = Data()
        var wireBytes = 0
        var durations: [Double] = []
        var predicted = 0
        var firstMessage: Data?
        var firstImage: CGImage?

        for index in 0..<count {
            try drawEditor(source, scroll: max(0, index - 29) * 5)
            appendPixels(source, into: &raw)
            let start = DispatchTime.now().uptimeNanoseconds
            guard let packet = try await encoder.encode(source, at: CMTime(value: Int64(index), timescale: fps),
                                                        forceKeyFrame: index == 0) else {
                throw RemoteError("编码器丢弃了测试帧。")
            }
            let message = try packet.message()
            let parsed = try WindowVideoFrame(payload: Data(message.dropFirst(6)))
            guard let frame = try await decoder.decode(parsed), frame.width == width, frame.height == height else {
                throw RemoteError("解码的画面尺寸与基准输入不一致。")
            }
            if parsed.parameters == nil { predicted += 1 }
            if index == 0 { firstMessage = message; firstImage = frame.image }
            if index == 75, let path = CommandLine.arguments.dropFirst().first {
                try writePreview(frame.image, nextTo: path)
            }
            wireBytes += message.count
            durations.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        guard predicted > 0 else { throw RemoteError("未测试到跨帧预测。") }

        let resizedEncoder = try H264Encoder(width: 640, height: 360)
        let resized = try imageBuffer(width: 640, height: 360)
        try drawEditor(resized, scroll: 0)
        guard let packet = try await resizedEncoder.encode(resized, at: .zero, forceKeyFrame: true),
              let frame = try await decoder.decode(packet), frame.width == 640, frame.height == 360 else {
            throw RemoteError("解码器无法重新配置视频尺寸。")
        }
        if let firstMessage, let firstImage { try await checkRFB(video: firstMessage, jpegImage: firstImage) }
        try await compareCaptureQuality()
        if let path = CommandLine.arguments.dropFirst().first { try raw.write(to: URL(fileURLWithPath: path)) }
        let ordered = durations.sorted()
        let p95 = ordered[Int(Double(count - 1) * 0.95)]
        let mean = durations.reduce(0, +) / Double(count)
        let kbps = Double(wireBytes * 8 * Int(fps)) / Double(count * 1000)
        print(String(format: "%dx%d · %d frames · %.1f kb/s · mean %.2f ms · p95 %.2f ms",
                     width, height, count, kbps, mean, p95))
    }

    static func compareCaptureQuality() async throws {
        let legacy = try JSONDecoder().decode(WindowVideoSettings.self, from: Data(#"{"useH264":true}"#.utf8))
        guard legacy.quality == .standard else { throw RemoteError("旧版请求应继续使用标准清晰度。") }
        let logicalSize = CGSize(width: 1280, height: 720)
        for (quality, scale) in [(WindowCaptureQuality.standard, 1), (.high, 2)] {
            let size = quality.captureSize(points: logicalSize, pointPixelScale: 2)
            let width = Int(size.width)
            let height = Int(size.height)
            guard width == 1280 * scale, height == 720 * scale,
                  quality.captureSize(points: CGSize(width: 1000, height: 2000), pointPixelScale: 2).height <= CGFloat(quality.maxDimension) else {
                throw RemoteError("采集尺寸与清晰度选项不一致。")
            }
            let source = try imageBuffer(width: width, height: height)
            let encoder = try H264Encoder(width: width, height: height)
            let decoder = H264Decoder(quality: quality)
            for (phase, moving) in [("static", false), ("scroll", true)] {
                var bytes = 0
                for index in 0..<30 {
                    try drawEditor(source, scroll: moving ? index * 5 : 0, scale: scale)
                    let time = CMTime(value: Int64((moving ? 30 : 0) + index), timescale: 30)
                    guard let packet = try await encoder.encode(source, at: time, forceKeyFrame: index == 0),
                          let frame = try await decoder.decode(packet),
                          frame.width == width, frame.height == height else {
                        throw RemoteError("清晰度测试的解码尺寸不一致。")
                    }
                    bytes += try packet.message().count
                }
                print(String(format: "%@ %dx%d %@: %.2f Mb/s", quality.rawValue, width, height, phase, Double(bytes * 8) / 1_000_000))
            }
        }
    }

    @MainActor
    static func checkRFB(video: Data, jpegImage: CGImage) async throws {
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw RemoteError("无法准备 JPEG 回退测试。")
        }
        CGImageDestinationAddImage(destination, jpegImage, nil)
        guard CGImageDestinationFinalize(destination) else { throw RemoteError("无法创建 JPEG 测试帧。") }
        var transcript = rfbVersion
        transcript.append(contentsOf: [1, 1, 0, 0, 0, 0])
        transcript.put(UInt16(jpegImage.width))
        transcript.put(UInt16(jpegImage.height))
        transcript.append(pixelFormat)
        transcript.put(UInt32(4))
        transcript.append(contentsOf: "test".utf8)
        transcript.append(video)

        transcript.append(contentsOf: [windowVideoMessage, 1])
        transcript.put(UInt32(5))
        transcript.append(contentsOf: [0, 0, 0, 1, 0])
        transcript.append(contentsOf: [windowVideoMessage, 0])

        transcript.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 0])
        transcript.put(UInt16(jpegImage.width))
        transcript.put(UInt16(jpegImage.height))
        transcript.put(Int32(7))
        transcript.append(0x90)
        var length = jpeg.length
        for _ in 0..<3 {
            let next = length >> 7
            transcript.append(UInt8(length & 127) | (next > 0 ? 128 : 0))
            if next == 0 { break }
            length = next
        }
        transcript.append(jpeg as Data)
        let wire = VideoFixture(transcript)
        var codecs: [String] = []
        var frames: [DesktopFrame] = []
        do {
            try await RFBClient(wire: wire).run(password: "", windowHost: true, windowCodec: { codecs.append($0) }) { _ in
            } frame: { frames.append($0) }
        } catch is EndOfVideoFixture {}
        guard codecs == ["H.264", "Tight JPEG"], frames.count == 2,
              wire.sent.count == 9, wire.sent[6] == Data([windowVideoMessage, 0]) else {
            throw RemoteError("RFB H.264 或 JPEG 回退验证失败。")
        }
        print("RFB push, decoder failure feedback, and JPEG fallback passed.")
    }

    @MainActor
    static func checkDesktopUpdates() async throws {
        var transcript = rfbVersion
        transcript.append(contentsOf: [1, 1, 0, 0, 0, 0])
        transcript.put(UInt16(4))
        transcript.put(UInt16(4))
        transcript.append(pixelFormat)
        transcript.put(UInt32(0))

        func rectangle(x: UInt16, y: UInt16, width: UInt16, height: UInt16, encoding: Int32) {
            transcript.append(contentsOf: [0, 0, 0, 1])
            transcript.put(x)
            transcript.put(y)
            transcript.put(width)
            transcript.put(height)
            transcript.put(encoding)
        }
        rectangle(x: 0, y: 0, width: 4, height: 4, encoding: 0)
        for value in UInt8(1)...16 { transcript.append(contentsOf: [value, 0, 0, 0]) }
        rectangle(x: 0, y: 1, width: 4, height: 3, encoding: 1)
        transcript.append(contentsOf: [0, 0, 0, 0])
        rectangle(x: 0, y: 0, width: 4, height: 3, encoding: 1)
        transcript.append(contentsOf: [0, 0, 0, 1])
        rectangle(x: 1, y: 2, width: 2, height: 1, encoding: 0)
        transcript.append(contentsOf: [33, 0, 0, 0, 44, 0, 0, 0])
        // Both rectangles use the same zlib stream with sync flushes.
        rectangle(x: 0, y: 3, width: 2, height: 1, encoding: 6)
        transcript.put(UInt32(15))
        transcript.append(contentsOf: [120, 156, 50, 103, 96, 96, 112, 2, 98, 0, 0, 0, 0, 255, 255])
        rectangle(x: 2, y: 3, width: 2, height: 1, encoding: 6)
        transcript.put(UInt32(11))
        transcript.append(contentsOf: [242, 5, 226, 8, 32, 6, 0, 0, 0, 255, 255])
        // DesktopSize followed by a pixel rectangle in the same FramebufferUpdate.
        transcript.append(contentsOf: [0, 0, 0, 2])
        transcript.put(UInt16(0)); transcript.put(UInt16(0)); transcript.put(UInt16(2)); transcript.put(UInt16(2)); transcript.put(Int32(-223))
        transcript.put(UInt16(0)); transcript.put(UInt16(0)); transcript.put(UInt16(2)); transcript.put(UInt16(2)); transcript.put(Int32(0))
        for value in UInt8(91)...94 { transcript.append(contentsOf: [value, 0, 0, 0]) }

        let expected: [[UInt8]] = [
            Array(1...16),
            [1, 2, 3, 4] + Array(1...12),
            Array(1...12) + [9, 10, 11, 12],
            Array(1...9) + [33, 44, 12, 9, 10, 11, 12],
            Array(1...9) + [33, 44, 12, 55, 66, 11, 12],
            Array(1...9) + [33, 44, 12, 55, 66, 77, 88],
            Array(91...94)
        ]
        let damage: [CGRect?] = [nil, CGRect(x: 0, y: 1, width: 4, height: 3),
                                 CGRect(x: 0, y: 0, width: 4, height: 3), CGRect(x: 1, y: 2, width: 2, height: 1),
                                 CGRect(x: 0, y: 3, width: 2, height: 1), CGRect(x: 2, y: 3, width: 2, height: 1), nil]
        func matches(_ frame: DesktopFrame, index: Int) -> Bool {
            guard expected.indices.contains(index), frame.changedPixels == damage[index],
                  let source = frame.image.dataProvider?.data else { return false }
            let bytes = source as Data
            return stride(from: 0, to: bytes.count, by: 4).map { bytes[$0] } == expected[index]
        }
        for keepAllFrames in [false, true] {
            var retained: [DesktopFrame] = []
            var index = 0
            var valid = true
            do {
                try await RFBClient(wire: VideoFixture(transcript)).run(password: "", windowHost: false) { _ in
                } frame: { frame in
                    valid = valid && matches(frame, index: index)
                    let first = keepAllFrames ? 0 : index - retained.count
                    for (offset, earlier) in retained.enumerated() {
                        valid = valid && matches(earlier, index: first + offset)
                    }
                    if !keepAllFrames { retained.removeAll(keepingCapacity: true) }
                    retained.append(frame)
                    index += 1
                }
            } catch is EndOfVideoFixture {}
            guard index == expected.count, valid else {
                throw RemoteError("VNC framebuffer pixels or damage changed incorrectly after a desktop update.")
            }
        }
        print("RFB buffered reads, desktop damage, overlapping CopyRect, Zlib, and frame snapshots passed.")
    }

    @MainActor
    static func checkDesktopRequestTiming() async throws {
        for continuous in [false, true] {
            var transcript = rfbVersion
            transcript.append(contentsOf: [1, 1, 0, 0, 0, 0])
            transcript.put(UInt16(2))
            transcript.put(UInt16(2))
            transcript.append(pixelFormat)
            transcript.put(UInt32(0))
            if continuous { transcript.append(150) }

            func rectangle(width: UInt16, encoding: Int32) {
                transcript.append(contentsOf: [0, 0, 0, 1])
                transcript.put(UInt16(0))
                transcript.put(UInt16(0))
                transcript.put(width)
                transcript.put(UInt16(2))
                transcript.put(encoding)
            }
            rectangle(width: 2, encoding: 0)
            let firstPixels = transcript.count
            transcript.append(Data(repeating: 1, count: 16))
            rectangle(width: 3, encoding: -223)
            if continuous { transcript.append(150) }
            rectangle(width: 3, encoding: 0)
            let lastPixels = transcript.count
            transcript.append(Data(repeating: 2, count: 24))

            func request(type: UInt8 = 3, incremental: Bool, width: UInt8) -> Data {
                Data([type, incremental ? 1 : 0, 0, 0, 0, 0, 0, width, 0, 2])
            }
            let full = request(incremental: false, width: 2)
            let incremental = request(incremental: true, width: 2)
            let resizedFull = request(incremental: false, width: 3)
            let resizedIncremental = request(incremental: true, width: 3)
            let enable = request(type: 150, incremental: true, width: 2)
            let resizeStream = request(type: 150, incremental: true, width: 3)
            let fixture = VideoFixture(transcript)
            fixture.expectedRequests = [
                firstPixels: continuous ? [full, enable] : [full, incremental],
                lastPixels: continuous
                    ? [full, enable, resizeStream, resizedFull, resizedIncremental, resizedIncremental]
                    : [full, incremental, incremental, resizedFull, resizedIncremental]
            ]
            var widths: [Int] = []
            var streaming: [Bool] = []
            do {
                try await RFBClient(wire: fixture).run(password: "", windowHost: false, mode: .lowLatency,
                    continuousUpdates: { streaming.append($0) }, connected: { _ in }, frame: { widths.append($0.width) })
            } catch is EndOfVideoFixture {}
            guard streaming == (continuous ? [true, false] : []), widths == [2, 3],
                  fixture.expectedRequests.isEmpty else {
                throw RemoteError("VNC did not finish both frames with the expected update mode.")
            }
        }
        print("RFB pipelined requests, resize, continuous updates, and fallback passed.")
    }

    @MainActor
    static func checkWindowScrollNegotiation() async throws {
        var transcript = rfbVersion
        transcript.append(contentsOf: [1, 1, 0, 0, 0, 0])
        transcript.put(UInt16(640))
        transcript.put(UInt16(480))
        transcript.append(pixelFormat)
        transcript.put(UInt32(0))
        for hostSupportsPixelScroll in [false, true] {
            var server = transcript
            if hostSupportsPixelScroll { server.append(windowScrollMessage) }
            let fixture = VideoFixture(server)
            var confirmed = false
            do {
                try await RFBClient(wire: fixture).run(password: "", windowHost: true,
                    pixelScrollAvailable: { confirmed = true }, connected: { _ in }, frame: { _ in })
            } catch is EndOfVideoFixture {}
            let encodingList = fixture.sent.first { $0.first == 2 }
            guard let encodingList, encodingList.count >= 8,
                  stride(from: 4, to: encodingList.count, by: 4).contains(where: {
                      encodingList.number($0, as: Int32.self) == windowScrollEncoding
                  }),
                  confirmed == hostSupportsPixelScroll else {
                throw RemoteError("The client did not negotiate pixel scrolling correctly.")
            }
        }
        let message = pixelScrollMessage(x: 285, y: 100, deltaX: -5, deltaY: 7)
        guard message == Data([windowScrollMessage, 1, 29, 0, 100, 255, 251, 0, 7]) else {
            throw RemoteError("The pixel scroll message changed the direction or position of the scroll.")
        }
        print("Window trackpad scroll capability, compatibility, and signed deltas passed.")
    }

    @MainActor
    static func checkWindowDiagnostics() async throws {
        var transcript = rfbVersion
        transcript.append(contentsOf: [1, 1, 0, 0, 0, 0])
        transcript.put(UInt16(640))
        transcript.put(UInt16(480))
        transcript.append(pixelFormat)
        transcript.put(UInt32(0))
        let build = WindowBuildInfo(version: "0.2.31", build: "33", buildID: "test")
        let buildPayload = try JSONEncoder().encode(build)
        transcript.append(contentsOf: [windowDiagnosticsMessage, 0])
        transcript.put(UInt32(buildPayload.count))
        transcript.append(buildPayload)
        transcript.append(contentsOf: [windowDiagnosticsMessage, 1])
        transcript.put(UInt32(42))
        transcript.put(UInt64(1_000))
        var events: [WindowDiagnosticEvent] = []
        let fixture = VideoFixture(transcript)
        do {
            try await RFBClient(wire: fixture).run(password: "", windowHost: true,
                windowDiagnostics: { events.append($0) }, connected: { _ in }, frame: { _ in })
        } catch is EndOfVideoFixture {}
        guard let encodings = fixture.sent.first(where: { $0.first == 2 }),
              stride(from: 4, to: encodings.count, by: 4).contains(where: {
                  encodings.number($0, as: Int32.self) == windowDiagnosticsEncoding
              }),
              events == [.hostBuild(build), .probeReply(sequence: 42, inputsReceived: 1_000)],
              windowDiagnosticProbe(42) == Data([windowDiagnosticsMessage, 1, 0, 0, 0, 42]) else {
            throw RemoteError("Window build or active-session probe did not round trip.")
        }
        for status in [WindowHostStatus.rejected, .temporarilyUnavailable] {
            let reason = Data("Unavailable".utf8)
            var reply = Data([status.rawValue])
            reply.put(UInt32(reason.count))
            reply.append(reason)
            do {
                try await readHostStatus(VideoFixture(reply))
                throw RemoteError("An unavailable window was accepted.")
            } catch let error as WindowHostRejection {
                guard error.message == "Unavailable", error.isTemporary == (status == .temporarilyUnavailable) else {
                    throw RemoteError("The Host reply did not preserve whether a window can reappear.")
                }
            }
        }
        print("Window build, active-session probes, and temporary-window status passed.")
    }

    @MainActor
    static func checkTextStream() async throws {
        let width = 128
        let height = 96
        let encoder = WindowTextEncoder(width: width, height: height)
        let rowBytes = width * 4
        let first = Data((0..<height).flatMap { y in
            (0..<width).flatMap { x in [UInt8(y), UInt8(x % 8), 45, 255] }
        })
        var scrolled = Data(first.dropFirst(rowBytes * 4))
        scrolled.append(Data(repeating: 200, count: rowBytes * 4))
        var edited = scrolled
        edited.replaceSubrange(513..<516, with: [81, 70, 60])
        var seed: UInt32 = 36
        let noisy = Data((0..<first.count).map { _ in
            seed = 1_664_525 &* seed &+ 1_013_904_223
            return UInt8(seed >> 24)
        })
        guard let initialUpdate = try await encoder.update(first),
              let scrollUpdate = try await encoder.update(scrolled),
              let editUpdate = try await encoder.update(edited),
              try await encoder.update(edited) == nil,
              let noisyUpdate = try await encoder.update(noisy),
              initialUpdate.number(12, as: Int32.self) == 6,
              scrollUpdate.number(12, as: Int32.self) == 1,
              noisyUpdate.number(12, as: Int32.self) == 0,
              scrollUpdate.count < initialUpdate.count,
              editUpdate.count < initialUpdate.count else {
            throw RemoteError("Text updates did not compress, reuse the scroll, skip an idle frame, and fall back to raw as expected.")
        }

        var transcript = rfbVersion
        transcript.append(contentsOf: [1, 1, 0, 0, 0, 0])
        transcript.put(UInt16(8))
        transcript.put(UInt16(8))
        transcript.append(pixelFormat)
        transcript.put(UInt32(0))
        transcript.append(WindowTextEncoder.startMessage(width: width, height: height))
        for update in [initialUpdate, scrollUpdate, editUpdate, noisyUpdate] { transcript.append(update) }
        let resized = Data(repeating: 31, count: 32 * 32 * 4)
        let resizedEncoder = WindowTextEncoder(width: 32, height: 32)
        guard let resizedUpdate = try await resizedEncoder.update(resized) else {
            throw RemoteError("No initial update after resize.")
        }
        transcript.append(WindowTextEncoder.startMessage(width: 32, height: 32))
        transcript.append(resizedUpdate)

        // Verify >= 64 KiB frame compression and lossless pull fallback after stream stop.
        let largeWidth = 256
        let largeHeight = 128
        let large = Data((0..<largeHeight).flatMap { y in
            (0..<largeWidth).flatMap { x in [UInt8(y & 0xff), UInt8(x & 0x1f), 90, 255] }
        })
        let largeEncoder = WindowTextEncoder(width: largeWidth, height: largeHeight)
        guard let largeUpdate = try await largeEncoder.update(large),
              largeUpdate.number(12, as: Int32.self) == 6 else {
            throw RemoteError("Large text frame did not encode with Zlib.")
        }
        transcript.append(contentsOf: [windowVideoMessage, 0])
        transcript.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 0])
        transcript.put(UInt16(largeWidth))
        transcript.put(UInt16(largeHeight))
        transcript.put(Int32(-223))
        transcript.append(largeUpdate)
        transcript.append(contentsOf: [0, 0, 0, 0])

        var frames: [DesktopFrame] = []
        var codecs: [String] = []
        let wire = VideoFixture(transcript)
        do {
            try await RFBClient(wire: wire).run(password: "", windowHost: true, preferText: true,
                windowCodec: { codecs.append($0) }, connected: { _ in }, frame: { frames.append($0) })
        } catch is EndOfVideoFixture {}
        guard codecs == [localized("文本 · 无损")],
              wire.sent.filter({ $0.count == 10 && $0.first == 3 }).count == 5,
              frames.map(\.width) == [width, width, width, width, 32, largeWidth],
              frames.compactMap({ $0.image.dataProvider?.data.map { $0 as Data } }) == [first, scrolled, edited, noisy, resized, large] else {
            throw RemoteError("The push stream changed pixels or downgraded codecs across fallback.")
        }
        print("Text stream: \(initialUpdate.count) bytes full, \(scrollUpdate.count) scrolling, \(editUpdate.count) small edit. All pixels matched.")
    }

    static func writePreview(_ image: CGImage, nextTo input: String) throws {
        let path = URL(fileURLWithPath: input).deletingPathExtension().appendingPathExtension("png")
        guard let destination = CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw RemoteError("无法创建 H.264 清晰度测试图。")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw RemoteError("无法写入 H.264 清晰度测试图。") }
    }

    static func imageBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &result)
        guard status == kCVReturnSuccess, let result else { throw RemoteError("无法创建本地视频测试像素。") }
        return result
    }

    static func drawEditor(_ image: CVPixelBuffer, scroll: Int, scale: Int = 1) throws {
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let pixelWidth = CVPixelBufferGetWidth(image)
        let pixelHeight = CVPixelBufferGetHeight(image)
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1),
              let context = CGContext(data: luma, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                bytesPerRow: lumaRow, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw RemoteError("无法绘制本地视频测试文本。")
        }
        memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * (pixelHeight / 2))
        let width = pixelWidth / scale
        let height = pixelHeight / scale
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.setFillColor(gray: 0.13, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 0.23, alpha: 1)
        context.fill(CGRect(x: 0, y: height - 30, width: width, height: 30))
        let font = CTFontCreateWithName("Menlo" as CFString, 12, nil)
        for index in 0..<(height / 16 + 1) {
            let row = index + scroll / 16
            let text = String(format: "%4d    let result_%04d = render(window: frame.%@, index: %d)", row, row,
                              row.isMultiple(of: 3) ? "origin" : "bounds", 7241 &* row % 10_000)
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                    CGColor(gray: row.isMultiple(of: 3) ? 0.7 : 0.87, alpha: 1)
            ]
            context.textPosition = CGPoint(x: 16, y: height - 49 - (index * 16) + scroll % 16)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
        }
    }

    static func appendPixels(_ image: CVPixelBuffer, into raw: inout Data) {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let rowBytes = CVPixelBufferGetWidth(image)
        for plane in 0..<CVPixelBufferGetPlaneCount(image) {
            guard let start = CVPixelBufferGetBaseAddressOfPlane(image, plane) else { continue }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(image, plane) {
                raw.append(start.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: rowBytes)
            }
        }
    }
}

private struct EndOfVideoFixture: Error {}

private final class VideoFixture: RFBTransport {
    private let bytes: Data
    private let reader = RFBReadBuffer()
    private var offset = 0
    private var consumed = 0
    var expectedRequests: [Int: [Data]] = [:]
    private(set) var sent: [Data] = []

    init(_ bytes: Data) { self.bytes = bytes }

    func read(_ count: Int) async throws -> Data {
        if let expected = expectedRequests.removeValue(forKey: consumed) {
            let requests = sent.filter { $0.count == 10 && ($0.first == 3 || $0.first == 150) }
            guard requests == expected else { throw RemoteError("VNC sent an unexpected sequence of update requests before the pixels.") }
        }
        let data = try await reader.read(count) { _ in
            let size = min(19, bytes.count - offset)
            guard size > 0 else { throw EndOfVideoFixture() }
            defer { offset += size }
            return bytes.subdata(in: offset..<(offset + size))
        }
        consumed += count
        return data
    }

    func send(_ data: Data) async throws { sent.append(data) }
}
