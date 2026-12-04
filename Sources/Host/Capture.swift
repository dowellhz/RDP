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

struct CapturedWindow {
    let image: CGImage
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
            }) else { throw RemoteError(localized("所选窗口已关闭、最小化或离开当前桌面。")) }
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
        input.setFrame(window.frame, title: window.title ?? "", width: image.width, height: image.height)
        return CapturedWindow(image: image)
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
