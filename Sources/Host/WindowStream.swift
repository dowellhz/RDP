import CoreMedia
import Foundation
import ScreenCaptureKit

private final class WindowStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let frames = AsyncThrowingStream<CMSampleBuffer, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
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
            frames.continuation.finish(throwing: WindowCaptureStalled())
            return
        }
        // Idle confirms capture is running even though there is no new image to send.
        if status == .idle || (status == .complete && CMSampleBufferGetImageBuffer(buffer) != nil) {
            lock.withLock { lastActivity = clock.now }
            if status == .complete { frames.continuation.yield(buffer) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        frames.continuation.finish(throwing: error)
    }
}

private struct WindowResized: Error {}

private struct WindowCaptureStalled: LocalizedError {
    var errorDescription: String? { localized("窗口视频采集停止更新。") }
}

@MainActor
func streamWindowVideo(_ capture: WindowCapture, bitrateKbps: Int?, textMode: Bool = false, to wire: Wire) async throws {
    while !Task.isCancelled {
        do {
            try await streamUntilResize(capture, bitrateKbps: bitrateKbps, textMode: textMode, to: wire)
            return
        } catch is WindowResized {
            // Reconfigure capture and send a fresh keyframe at the new dimensions.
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
            output.frames.continuation.finish(throwing: RemoteError(localized("窗口视频未收到首帧。")))
        }
    }
    let health = Task {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if output.stalled {
                output.frames.continuation.finish(throwing: WindowCaptureStalled())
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
                output.frames.continuation.finish(throwing: error)
                return
            }
        }
    }
    do {
        defer {
            startup.cancel()
            health.cancel()
            geometry.cancel()
        }
        var first = true
        for try await frame in output.frames.stream {
            try Task.checkCancellation()
            guard let buffer = CMSampleBufferGetImageBuffer(frame) else { continue }
            guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else {
                throw RemoteError(localized("窗口采集返回了意外的视频尺寸。"))
            }
            var message: Data
            if let textEncoder {
                guard let update = try await textEncoder.update(buffer) else { continue }
                message = first ? WindowTextEncoder.startMessage(width: width, height: height) : Data()
                message.append(update)
            } else {
                guard let packet = try await encoder?.encode(buffer, at: CMSampleBufferGetPresentationTimeStamp(frame),
                                                             forceKeyFrame: first) else { continue }
                if first && packet.parameters == nil { throw RemoteError(localized("窗口视频未收到关键帧。")) }
                message = try packet.message()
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
