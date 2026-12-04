import CoreMedia
import Foundation
import VideoToolbox

final class H264Encoder {
    private let session: VTCompressionSession

    init(width: Int, height: Int, fps: Int = 30, bitrateKbps: Int? = nil) throws {
        let specification = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue!,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue!
        ] as CFDictionary
        var created: VTCompressionSession?
        let result = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: specification, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard result == noErr, let created else { throw failure(localized("无法启用硬件 H.264 编码"), result) }
        let bitrate = bitrateKbps.map { $0 * 1_000 } ?? max(900_000, min(5_000_000, width * height * 3))
        do {
            try Self.set(created, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
            try Self.set(created, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
            try Self.set(created, kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
            try Self.set(created, kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
            _ = VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
            let ready = VTCompressionSessionPrepareToEncodeFrames(created)
            if ready != noErr { throw failure(localized("H.264 编码会话无法开始"), ready) }
        } catch {
            VTCompressionSessionInvalidate(created)
            throw error
        }
        session = created
    }

    deinit { VTCompressionSessionInvalidate(session) }

    private static func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef) throws {
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr { throw failure(localized("无法配置 H.264 编码"), status) }
    }

    func encode(_ image: CVPixelBuffer, at time: CMTime, forceKeyFrame: Bool = false) async throws -> WindowVideoFrame? {
        let properties = forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let sample: CMSampleBuffer? = try await withCheckedThrowingContinuation { reply in
            let status = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: time,
                duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { error, flags, sample in
                if error != noErr { reply.resume(throwing: failure(localized("H.264 编码失败"), error)) }
                else if flags.contains(.frameDropped) { reply.resume(returning: nil) }
                else if let sample { reply.resume(returning: sample) }
                else { reply.resume(throwing: RemoteError(localized("H.264 编码器未返回画面。"))) }
            }
            if status != noErr { reply.resume(throwing: failure(localized("H.264 编码请求失败"), status)) }
        }
        guard let sample, let buffer = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyFrame = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
        let parameters = isKeyFrame ? try Self.parameters(sample) : nil
        let length = CMBlockBufferGetDataLength(buffer)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        guard copied == noErr else { throw failure(localized("无法读取 H.264 数据"), copied) }
        return WindowVideoFrame(parameters: parameters, sample: data)
    }

    private static func parameters(_ sample: CMSampleBuffer) throws -> H264Parameters {
        guard let format = CMSampleBufferGetFormatDescription(sample) else {
            throw RemoteError(localized("H.264 编码器未返回视频格式。"))
        }
        func parameter(index: Int) throws -> Data {
            var source: UnsafePointer<UInt8>?
            var count = 0
            var header: Int32 = 0
            let result = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                parameterSetPointerOut: &source, parameterSetSizeOut: &count, parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: &header)
            guard result == noErr, header == 4, let source, count > 0 else {
                throw failure(localized("H.264 编码参数无效"), result)
            }
            return Data(bytes: source, count: count)
        }
        return try H264Parameters(sps: parameter(index: 0), pps: parameter(index: 1))
    }
}

private func failure(_ operation: String, _ status: OSStatus) -> RemoteError {
    RemoteError(localized("%1$@（%2$@）。", String(describing: operation), String(describing: status)))
}
