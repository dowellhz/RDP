import CoreMedia
import Foundation
import ScreenCaptureKit

private enum WindowStreamEvent {
    case frame(CMSampleBuffer)
    case refine
}

private final class WindowStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let events = AsyncThrowingStream<WindowStreamEvent, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let clock = ContinuousClock()
    private let lock = NSLock()
    private var lastActivity = ContinuousClock.now

    var stalled: Bool {
        lock.withLock { lastActivity.duration(to: clock.now) >= .seconds(8) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(buffer) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        guard let value = attachments?.first?[.status] as? Int, let status = SCFrameStatus(rawValue: value) else { return }
        if status == .stopped {
            events.continuation.finish(throwing: WindowCaptureStalled())
            return
        }
        // Idle confirms capture is running even though there is no new image to send.
        if status == .idle || (status == .complete && CMSampleBufferGetImageBuffer(buffer) != nil) {
            lock.withLock { lastActivity = clock.now }
            if status == .complete { events.continuation.yield(.frame(buffer)) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        events.continuation.finish(throwing: error)
    }
}

private struct WindowResized: Error {}

private struct WindowCaptureStalled: LocalizedError {
    var errorDescription: String? { localized("窗口视频采集停止更新。") }
}

@MainActor
func streamWindowVideo(_ capture: WindowCapture, bitrateKbps: Int?, textMode: Bool = false, to wire: Wire) async throws {
    var stallRetries = 1
    while !Task.isCancelled {
        do {
            try await streamUntilResize(capture, bitrateKbps: bitrateKbps, textMode: textMode, to: wire)
            return
        } catch is WindowResized {
            // Reconfigure capture and send a fresh keyframe at the new dimensions.
            continue
        } catch is WindowCaptureStalled where stallRetries > 0 {
            stallRetries -= 1
            continue
        }
    }
}

@MainActor
private func streamUntilResize(_ capture: WindowCapture, bitrateKbps: Int?, textMode: Bool, to wire: Wire) async throws {
    let fps = 30
    let window = try await capture.verifiedWindow()
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let configuration = windowConfiguration(for: filter, quality: capture.quality)
    let pointPixelScale = filter.pointPixelScale
    configuration.width = max(2, configuration.width & ~1)
    configuration.height = max(2, configuration.height & ~1)
    configuration.pixelFormat = textMode ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
    configuration.queueDepth = 3
    let width = configuration.width
    let height = configuration.height
    let encoder = textMode ? nil : try H264Encoder(width: width, height: height, fps: fps, bitrateKbps: bitrateKbps)
    let textEncoder = textMode ? WindowTextEncoder(width: width, height: height) : nil
    let output = WindowStreamOutput()
    let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
    try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "remote-window.capture"))
    try await stream.startCapture()

    let startup = Task {
        try? await Task.sleep(for: .seconds(4))
        if !Task.isCancelled {
            output.events.continuation.finish(throwing: RemoteError(localized("窗口视频未收到首帧。")))
        }
    }
    let health = Task {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if output.stalled {
                output.events.continuation.finish(throwing: WindowCaptureStalled())
                return
            }
        }
    }
    let geometry = Task {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .milliseconds(400))
                let current = try await capture.verifiedWindow()
                if current.frame.size != window.frame.size { throw WindowResized() }
                if capture.quality == .high,
                   SCContentFilter(desktopIndependentWindow: current).pointPixelScale != pointPixelScale {
                    throw WindowResized()
                }
                capture.input.setFrame(current.frame, width: width, height: height)
            } catch is CancellationError { return }
            catch {
                output.events.continuation.finish(throwing: error)
                return
            }
        }
    }
    var refinement: Task<Void, Never>?
    var lastNV12: CVPixelBuffer?
    var lastPTS = CMTime.zero
    do {
        defer {
            refinement?.cancel()
            startup.cancel()
            health.cancel()
            geometry.cancel()
        }
        var first = true
        for try await event in output.events.stream {
            try Task.checkCancellation()
            var message: Data
            switch event {
            case .refine:
                refinement = nil
                guard !first, let lastNV12, let encoder else { continue }
                lastPTS = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000))
                guard let packet = try await encoder.encode(lastNV12, at: lastPTS, forceKeyFrame: true) else { continue }
                message = try packet.message()
            case .frame(let frame):
                refinement?.cancel()
                refinement = nil
                guard let buffer = CMSampleBufferGetImageBuffer(frame) else { continue }
                guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else {
                    throw RemoteError(localized("窗口采集返回了意外的视频尺寸。"))
                }
                if let textEncoder {
                    guard let update = try await textEncoder.update(buffer) else { continue }
                    message = first ? WindowTextEncoder.startMessage(width: width, height: height) : Data()
                    message.append(update)
                } else {
                    let pts = CMSampleBufferGetPresentationTimeStamp(frame)
                    guard let packet = try await encoder?.encode(buffer, at: pts, forceKeyFrame: first) else { continue }
                    if first && packet.parameters == nil { throw RemoteError(localized("窗口视频未收到关键帧。")) }
                    message = try packet.message()
                    if packet.parameters == nil {
                        copyNV12(buffer, into: &lastNV12, width: width, height: height)
                        lastPTS = pts
                        refinement = Task {
                            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                            if !Task.isCancelled { output.events.continuation.yield(.refine) }
                        }
                    }
                }
            }
            startup.cancel()
            if first {
                capture.input.setFrame(window.frame, width: width, height: height)
                first = false
            }
            try Task.checkCancellation()
            try await wire.send(message)
        }
    } catch {
        try? await stream.stopCapture()
        throw error
    }
    try? await stream.stopCapture()
}

private func copyNV12(_ source: CVPixelBuffer, into destination: inout CVPixelBuffer?, width: Int, height: Int) {
    if destination == nil {
        var created: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created) == kCVReturnSuccess else {
            return
        }
        destination = created
    }
    guard let destination else { return }
    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(destination, [])
    defer {
        CVPixelBufferUnlockBaseAddress(destination, [])
        CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }
    for plane in 0..<min(CVPixelBufferGetPlaneCount(source), CVPixelBufferGetPlaneCount(destination)) {
        guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane),
              let dstBase = CVPixelBufferGetBaseAddressOfPlane(destination, plane) else { continue }
        let rows = min(CVPixelBufferGetHeightOfPlane(source, plane), CVPixelBufferGetHeightOfPlane(destination, plane))
        let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
        let dstStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane)
        let rowBytes = min(CVPixelBufferGetWidthOfPlane(source, plane) * (plane == 0 ? 1 : 2), min(srcStride, dstStride))
        for row in 0..<rows {
            dstBase.advanced(by: row * dstStride).copyMemory(from: srcBase.advanced(by: row * srcStride), byteCount: rowBytes)
        }
    }
}
