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
    private var offset = 0
    private(set) var sent: [Data] = []

    init(_ bytes: Data) { self.bytes = bytes }

    func read(_ count: Int) async throws -> Data {
        guard count <= bytes.count - offset else { throw EndOfVideoFixture() }
        defer { offset += count }
        return bytes.subdata(in: offset..<(offset + count))
    }

    func send(_ data: Data) async throws { sent.append(data) }
}
