import Foundation
import CoreGraphics

let windowVideoEncoding: Int32 = -50_102
let windowTextEncoding: Int32 = -50_105
let windowVideoMessage: UInt8 = 247
let windowTextStreamStarted: UInt8 = 2

struct H264Parameters: Equatable {
    let sps: Data
    let pps: Data
}

struct WindowVideoFrame {
    static let maxPayload = 4 * 1024 * 1024
    let parameters: H264Parameters?
    let sample: Data

    init(parameters: H264Parameters?, sample: Data) {
        self.parameters = parameters
        self.sample = sample
    }

    init(payload: Data) throws {
        guard payload.count > 4 else { throw RemoteError(localized("远端视频帧不完整。")) }
        let spsSize = Int(payload.number(0, as: UInt16.self))
        let ppsSize = Int(payload.number(2, as: UInt16.self))
        let sampleStart = 4 + spsSize + ppsSize
        guard (spsSize == 0) == (ppsSize == 0), sampleStart < payload.count else {
            throw RemoteError(localized("远端 H.264 参数无效。"))
        }
        if spsSize > 0 {
            parameters = H264Parameters(sps: payload.subdata(in: 4..<(4 + spsSize)),
                                        pps: payload.subdata(in: (4 + spsSize)..<sampleStart))
        } else {
            parameters = nil
        }
        sample = payload.subdata(in: sampleStart..<payload.count)
    }

    func message() throws -> Data {
        let sps = parameters?.sps ?? Data()
        let pps = parameters?.pps ?? Data()
        let length = 4 + sps.count + pps.count + sample.count
        guard length <= Self.maxPayload, sps.count <= UInt16.max, pps.count <= UInt16.max else {
            throw RemoteError(localized("H.264 帧超出允许的传输大小。"))
        }
        var data = Data([windowVideoMessage, 1])
        data.reserveCapacity(length + 6)
        data.put(UInt32(length))
        data.put(UInt16(sps.count))
        data.put(UInt16(pps.count))
        data.append(sps)
        data.append(pps)
        data.append(sample)
        return data
    }
}

enum WindowCaptureQuality: String, Codable {
    case standard
    case high

    var maxDimension: Int { self == .high ? 2560 : 1600 }

    func captureSize(points: CGSize, pointPixelScale: CGFloat) -> CGSize {
        let nativeScale = self == .high ? max(1, pointPixelScale) : 1
        let longestSide = max(points.width, points.height)
        let scale = longestSide > 0 ? min(nativeScale, CGFloat(maxDimension) / longestSide) : 1
        return CGSize(width: max(1, (points.width * scale).rounded()),
                      height: max(1, (points.height * scale).rounded()))
    }
}

struct WindowVideoSettings: Codable, Equatable {
    static let bitrateRange = 300...20_000
    var useH264 = true
    var bitrateKbps: Int?
    var captureQuality: WindowCaptureQuality?
    var textMode: Bool?

    var quality: WindowCaptureQuality { captureQuality ?? .standard }
    var useText: Bool { textMode == true }

    func validate() throws {
        if let bitrateKbps, !Self.bitrateRange.contains(bitrateKbps) {
            throw RemoteError(localized("目标码率请输入 300–20000 kbps。"))
        }
    }
}
