import AppKit
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

func shareableWindows() async throws -> [SCWindow] {
    guard CGPreflightScreenCaptureAccess() else {
        throw RemoteError(localized("请在远端的「隐私与安全性」中为 Remote Window Host 开启屏幕录制，然后重新打开辅助程序。"))
    }
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    return content.windows.filter {
        $0.isOnScreen && $0.windowLayer == 0 && $0.frame.width >= 80 && $0.frame.height >= 60 &&
        $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier && $0.owningApplication != nil
    }
}

func windowInfo(_ window: SCWindow) -> RemoteWindow {
    RemoteWindow(id: window.windowID, app: window.owningApplication?.applicationName ?? localized("应用"),
                 title: window.title ?? "", ownerPID: window.owningApplication?.processID)
}

struct WindowTemporarilyUnavailable: LocalizedError {
    var errorDescription: String? { localized("远端窗口暂时不可见。恢复窗口后会自动重新连接。") }
}

struct WindowCaptureClosed: LocalizedError {
    var errorDescription: String? { localized("所选窗口已关闭、最小化或离开当前桌面。") }
}

func hiddenWindowExists(id: CGWindowID, ownerPID: pid_t?) async throws -> Bool {
    let descriptions = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] ?? []
    if descriptions.contains(where: {
        $0[kCGWindowNumber as String] as? CGWindowID == id &&
            (ownerPID == nil || $0[kCGWindowOwnerPID as String] as? pid_t == ownerPID)
    }) {
        return true
    }
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    return content.windows.contains {
        $0.windowID == id && (ownerPID == nil || $0.owningApplication?.processID == ownerPID)
    }
}

struct CapturedWindow: Sendable {
    let image: CGImage
    let frame: CGRect
    var width: Int { image.width }
    var height: Int { image.height }

    func jpeg() throws -> Data {
        // Tight JPEG uses a three-byte compact length with at most 22 bits.
        for quality in [0.86, 0.65, 0.45] {
            let bytes = NSMutableData()
            guard let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw RemoteError(localized("无法编码窗口画面。"))
            }
            CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(encoder) else { throw RemoteError(localized("无法编码窗口画面。")) }
            if bytes.length <= 4_194_303 { return bytes as Data }
        }
        throw RemoteError(localized("窗口画面超出 VNC 编码大小。"))
    }

    /// Converts the captured image into 32-bit BGRA pixels matching `WindowTextEncoder` and RFB.
    func bgraPixels() throws -> Data {
        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let drew = data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress,
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: base, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                          space: space, bitmapInfo: info) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { throw RemoteError(localized("无法编码窗口画面。")) }
        return data
    }
}

@MainActor
final class WindowCapture {
    private var target: SCWindow
    private var refreshed = Date.distantPast
    let quality: WindowCaptureQuality
    let input: WindowInput

    init(target: SCWindow, quality: WindowCaptureQuality) {
        self.target = target
        self.quality = quality
        input = WindowInput(id: target.windowID, pid: target.owningApplication!.processID)
    }

    func verifiedWindow() async throws -> SCWindow {
        if Date().timeIntervalSince(refreshed) >= 0.4 {
            let windows = try await shareableWindows()
            guard let current = windows.first(where: {
                $0.windowID == target.windowID && $0.owningApplication?.processID == target.owningApplication?.processID
            }) else {
                if try await hiddenWindowExists(id: target.windowID, ownerPID: target.owningApplication?.processID) {
                    throw WindowTemporarilyUnavailable()
                }
                throw WindowCaptureClosed()
            }
            target = current
            refreshed = Date()
        }
        return target
    }

    func nextFrame() async throws -> CapturedWindow {
        let window = try await verifiedWindow()
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = windowConfiguration(for: filter, quality: quality)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return CapturedWindow(image: image, frame: window.frame)
    }
}

func windowConfiguration(for filter: SCContentFilter, quality: WindowCaptureQuality) -> SCStreamConfiguration {
    let configuration = SCStreamConfiguration()
    let size = quality.captureSize(points: filter.contentRect.size, pointPixelScale: CGFloat(filter.pointPixelScale))
    configuration.width = Int(size.width)
    configuration.height = Int(size.height)
    configuration.ignoreShadowsSingleWindow = true
    configuration.ignoreGlobalClipSingleWindow = true
    configuration.showsCursor = false
    return configuration
}
