import CoreVideo
import Foundation
import zlib

actor WindowTextEncoder {
    private struct Region {
        let x: Int
        let y: Int
        let width: Int
        var height: Int

        func appendHeader(_ encoding: Int32, to message: inout Data) {
            message.put(UInt16(x))
            message.put(UInt16(y))
            message.put(UInt16(width))
            message.put(UInt16(height))
            message.put(encoding)
        }
    }

    private struct Scroll {
        let sourceY: Int
        let destination: Region
    }

    private let width: Int
    private let height: Int
    private var previous: Data?
    private var stride: Int { width * 4 }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    static func startMessage(width: Int, height: Int) -> Data {
        var message = Data([windowVideoMessage, windowTextStreamStarted, 0, 0, 0, 1])
        Region(x: 0, y: 0, width: width, height: height).appendHeader(-223, to: &message)
        return message
    }

    func update(_ buffer: CVPixelBuffer) throws -> Data? {
        try update(copyPixels(buffer))
    }

    private func copyPixels(_ buffer: CVPixelBuffer) throws -> Data {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw RemoteError(localized("无法读取窗口像素。"))
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw RemoteError(localized("无法读取窗口像素。"))
        }
        let sourceStride = CVPixelBufferGetBytesPerRow(buffer)
        var pixels = Data(count: stride * height)
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for row in 0..<height {
                bytes.baseAddress!.advanced(by: row * stride)
                    .copyMemory(from: base.advanced(by: row * sourceStride), byteCount: stride)
            }
        }
        return pixels
    }

    func update(_ pixels: Data) throws -> Data? {
        guard pixels.count == stride * height else { throw RemoteError(localized("无法读取窗口像素。")) }
        if previous == pixels { return nil }
        let full = Region(x: 0, y: 0, width: width, height: height)
        let scroll: Scroll?
        var regions: [Region]
        if let previous {
            (scroll, regions) = pixels.withUnsafeBytes { (current: UnsafeRawBufferPointer) in
                previous.withUnsafeBytes { (old: UnsafeRawBufferPointer) in
                    let current = current.baseAddress!
                    let old = old.baseAddress!
                    let scroll = scrollRegion(current: current, previous: old)
                    return (scroll, changedRegions(current: current, previous: old, scroll: scroll))
                }
            }
        } else {
            scroll = nil
            regions = [full]
        }
        if scroll == nil && regions.reduce(0, { $0 + $1.width * $1.height }) * 5 >= width * height * 3 {
            regions = [full]
        }

        var message = Data([0, 0])
        message.put(UInt16(regions.count + (scroll == nil ? 0 : 1)))
        if let scroll {
            scroll.destination.appendHeader(1, to: &message)
            message.put(UInt16(0))
            message.put(UInt16(scroll.sourceY))
        }
        for region in regions {
            try appendPixels(region, from: pixels, to: &message)
        }
        previous = pixels
        return message
    }

    private func scrollRegion(current: UnsafeRawPointer, previous: UnsafeRawPointer) -> Scroll? {
        // Repeated rows (notably empty terminal background) cannot identify a displacement.
        func checksum(_ base: UnsafeRawPointer, _ y: Int) -> UInt {
            crc32(0, base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), UInt32(stride))
        }
        var previousRows: [UInt: Int] = [:]
        for y in 0..<height {
            let hash = checksum(previous, y)
            previousRows[hash] = previousRows[hash] == nil ? y : -1
        }
        var candidates: [Int: Int] = [:]
        for y in Swift.stride(from: 0, to: height, by: 4) {
            guard let source = previousRows[checksum(current, y)], source >= 0 else { continue }
            let offset = source - y
            if offset != 0 && abs(offset) <= min(256, height / 2) {
                candidates[offset, default: 0] += 1
            }
        }
        guard let best = candidates.sorted(by: {
            $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
        }).first, best.value >= 3 else { return nil }
        let offset = best.key
        var bestStart = 0
        var bestLength = 0
        var runLength = 0
        for y in max(0, -offset)..<min(height, height - offset) {
            if memcmp(current.advanced(by: y * stride), previous.advanced(by: (y + offset) * stride), stride) == 0 {
                runLength += 1
                if runLength > bestLength {
                    bestLength = runLength
                    bestStart = y + 1 - runLength
                }
            } else {
                runLength = 0
            }
        }
        guard bestLength >= max(16, height / 3) else { return nil }
        return Scroll(sourceY: bestStart + offset,
                      destination: Region(x: 0, y: bestStart, width: width, height: bestLength))
    }

    private func changedRegions(current: UnsafeRawPointer, previous: UnsafeRawPointer, scroll: Scroll?) -> [Region] {
        var regions: [Region] = []
        // Split at the scroll boundaries so pixel rectangles never resend the copied rows.
        let bands = scroll.map {
            [0..<$0.destination.y, ($0.destination.y + $0.destination.height)..<height]
        } ?? [0..<height]
        for band in bands {
            for y in Swift.stride(from: band.lowerBound, to: band.upperBound, by: 32) {
                let rows = min(32, band.upperBound - y)
                var start = width
                var end = 0
                for x in Swift.stride(from: 0, to: width, by: 64) {
                    let columns = min(64, width - x)
                    let changed = (y..<(y + rows)).contains { row in
                        let offset = row * stride + x * 4
                        return memcmp(current.advanced(by: offset), previous.advanced(by: offset), columns * 4) != 0
                    }
                    if changed {
                        start = min(start, x)
                        end = x + columns
                    }
                }
                guard end > start else { continue }
                if let last = regions.last, last.x == start && last.width == end - start && last.y + last.height == y {
                    regions[regions.count - 1].height += rows
                } else {
                    regions.append(Region(x: start, y: y, width: end - start, height: rows))
                }
            }
        }
        return regions
    }

    private func appendPixels(_ region: Region, from pixels: Data, to message: inout Data) throws {
        let rowBytes = region.width * 4
        let offset = region.y * stride + region.x * 4
        let size = rowBytes * region.height
        let raw: Data
        if region.width == width {
            raw = pixels[offset..<(offset + size)]
        } else {
            var packed = Data(count: size)
            packed.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                pixels.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                    for row in 0..<region.height {
                        destination.baseAddress!.advanced(by: row * rowBytes)
                            .copyMemory(from: source.baseAddress!.advanced(by: offset + row * stride), byteCount: rowBytes)
                    }
                }
            }
            raw = packed
        }
        var compressedSize = compressBound(UInt(size))
        var compressed = Data(count: Int(compressedSize))
        let level = size >= 65_536 ? Z_DEFAULT_COMPRESSION : Z_BEST_SPEED
        let status = compressed.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            raw.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                compress2(output.baseAddress!.assumingMemoryBound(to: UInt8.self), &compressedSize,
                          input.baseAddress!.assumingMemoryBound(to: UInt8.self), UInt(size), level)
            }
        }
        guard status == Z_OK else { throw RemoteError(localized("无法压缩窗口文本画面。")) }
        if Int(compressedSize) + 4 < raw.count {
            region.appendHeader(6, to: &message)
            message.put(UInt32(compressedSize))
            message.append(compressed.prefix(Int(compressedSize)))
        } else {
            region.appendHeader(0, to: &message)
            message.append(raw)
        }
    }
}
