import CoreGraphics
import CoreMedia
import Foundation
import VideoToolbox

final class H264Decoder {
    private let quality: WindowCaptureQuality
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameters: H264Parameters?

    init(quality: WindowCaptureQuality = .standard) {
        self.quality = quality
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    func decode(_ packet: WindowVideoFrame) async throws -> DesktopFrame? {
        if let next = packet.parameters, next != parameters { try configure(next) }
        guard let session, let format else { throw RemoteError(localized("远端视频缺少 H.264 关键帧。")) }
        let sample = try makeSample(packet.sample, format: format)
        let buffer: CVPixelBuffer? = try await withCheckedThrowingContinuation { reply in
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                infoFlagsOut: nil) { error, _, image, _, _ in
                if error != noErr { reply.resume(throwing: decoderFailure(error)) }
                else { reply.resume(returning: image) }
            }
            if status != noErr { reply.resume(throwing: decoderFailure(status)) }
        }
        guard let buffer else { return nil }
        var image: CGImage?
        let result = VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        guard result == noErr, let image else { throw decoderFailure(result) }
        return DesktopFrame(image: image, width: image.width, height: image.height)
    }

    private func configure(_ parameters: H264Parameters) throws {
        var format: CMVideoFormatDescription?
        let status = parameters.sps.withUnsafeBytes { sps in
            parameters.pps.withUnsafeBytes { pps in
                let addresses = [sps.bindMemory(to: UInt8.self).baseAddress!, pps.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: addresses, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else { throw decoderFailure(status) }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let maxDimension = quality.maxDimension
        guard size.width > 0, size.height > 0, size.width <= maxDimension, size.height <= maxDimension else {
            throw RemoteError(localized("远端 H.264 视频尺寸超出范围。"))
        }
        var created: VTDecompressionSession?
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
        let result = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: attributes, outputCallback: nil,
            decompressionSessionOut: &created)
        guard result == noErr, let created else { throw decoderFailure(result) }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = created
        self.format = format
        self.parameters = parameters
    }

    private func makeSample(_ bytes: Data, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var allocated: CMBlockBuffer?
        let allocate = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &allocated)
        guard allocate == noErr, let block = allocated else { throw decoderFailure(allocate) }
        let copied = bytes.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: $0.count)
        }
        guard copied == noErr else { throw decoderFailure(copied) }
        var size = bytes.count
        var sample: CMSampleBuffer?
        let result = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard result == noErr, let sample else { throw decoderFailure(result) }
        return sample
    }
}

private func decoderFailure(_ status: OSStatus) -> RemoteError {
    RemoteError(localized("无法解码 H.264 窗口画面（%1$@）。", String(describing: status)))
}
