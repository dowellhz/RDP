import Foundation
import zlib

final class RFBInflator {
    private var stream: UnsafeMutablePointer<z_stream>?

    deinit {
        if let stream {
            inflateEnd(stream)
            stream.deinitialize(count: 1)
            stream.deallocate()
        }
    }

    // RFB carries consecutive sync-flushed chunks of a single zlib stream.
    func decompress(_ bytes: Data, maximum: Int) throws -> Data {
        guard maximum > 0 else { throw invalidCompression }
        return try withInput(bytes) { state in
            var result = Data()
            var scratch = Data(count: min(64 * 1024, maximum + 1))
            var done = false
            while !done {
                let capacity = min(scratch.count, maximum + 1 - result.count)
                let chunk = try scratch.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                    try inflateChunk(state, into: buffer.baseAddress!, capacity: capacity)
                }
                guard result.count + chunk.count <= maximum else { throw invalidCompression }
                result.append(scratch.prefix(chunk.count))
                done = chunk.done
            }
            return result
        }
    }

    // Encoding 6 has an exact output size. Leave one extra byte to detect
    // oversized output and let zlib consume a flush marker after the last pixel.
    func decompress(_ bytes: Data, exactSize: Int) throws -> Data {
        guard exactSize > 0 else { throw invalidCompression }
        var result = Data(count: exactSize + 1)
        let count = try withInput(bytes) { state in
            try result.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                var count = 0
                while true {
                    let chunk = try inflateChunk(state, into: buffer.baseAddress!.advanced(by: count),
                                                 capacity: buffer.count - count)
                    count += chunk.count
                    guard count <= exactSize else { throw invalidCompression }
                    if chunk.done { return count }
                }
            }
        }
        guard count == exactSize else { throw RemoteError(localized("Zlib 更新尺寸不符。")) }
        result.count = count
        return result
    }

    private func withInput<T>(_ bytes: Data, body: (UnsafeMutablePointer<z_stream>) throws -> T) throws -> T {
        guard !bytes.isEmpty else { throw invalidCompression }
        let state: UnsafeMutablePointer<z_stream>
        if let stream {
            state = stream
        } else {
            state = .allocate(capacity: 1)
            state.initialize(to: z_stream())
            let initStatus = inflateInit_(state, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else {
                state.deinitialize(count: 1)
                state.deallocate()
                throw invalidCompression
            }
            stream = state
        }
        return try bytes.withUnsafeBytes { input in
            state.pointee.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            state.pointee.avail_in = UInt32(bytes.count)
            defer { state.pointee.next_in = nil }
            return try body(state)
        }
    }

    private func inflateChunk(_ state: UnsafeMutablePointer<z_stream>, into buffer: UnsafeMutableRawPointer,
                              capacity: Int) throws -> (count: Int, done: Bool) {
        state.pointee.next_out = buffer.assumingMemoryBound(to: UInt8.self)
        state.pointee.avail_out = UInt32(capacity)
        let status = inflate(state, Z_SYNC_FLUSH)
        state.pointee.next_out = nil
        let count = capacity - Int(state.pointee.avail_out)
        if status == Z_STREAM_END {
            guard state.pointee.avail_in == 0, inflateReset(state) == Z_OK else { throw invalidCompression }
            return (count, true)
        }
        if status == Z_BUF_ERROR && count == 0 && state.pointee.avail_in == 0 { return (0, true) }
        guard status == Z_OK else { throw invalidCompression }
        return (count, state.pointee.avail_in == 0 && state.pointee.avail_out != 0)
    }
}

private var invalidCompression: RemoteError { RemoteError(localized("远端发送了无效的 VNC 压缩数据。")) }

struct ZRLETiles {
    private let bytes: Data
    private var offset = 0

    init(bytes: Data) { self.bytes = bytes }

    func finish() throws {
        guard offset == bytes.count else { throw invalidCompression }
    }

    mutating func tile(width: Int, height: Int) throws -> Data {
        let area = width * height
        let mode = try byte()
        var pixels = Data(count: area * 4)
        try pixels.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            if mode == 0 {
                let sourceCount = area * 3
                guard sourceCount <= bytes.count - offset else { throw invalidCompression }
                bytes.withUnsafeBytes { source in
                    for index in 0..<area {
                        let at = offset + index * 3
                        let value = UInt32(source[at]) | UInt32(source[at + 1]) << 8 | UInt32(source[at + 2]) << 16
                        destination.storeBytes(of: value.littleEndian, toByteOffset: index * 4, as: UInt32.self)
                    }
                }
                offset += sourceCount
                return
            }
            if mode == 1 {
                let value = try color()
                for index in 0..<area { destination.storeBytes(of: value, toByteOffset: index * 4, as: UInt32.self) }
                return
            }
            if (2...16).contains(mode) {
                let colors = try palette(Int(mode))
                let bits = mode == 2 ? 1 : mode <= 4 ? 2 : 4
                let mask = UInt8((1 << bits) - 1)
                for y in 0..<height {
                    var packed: UInt8 = 0
                    for x in 0..<width {
                        let shift = 8 - bits - ((x * bits) % 8)
                        if shift == 8 - bits { packed = try byte() }
                        let index = Int((packed >> shift) & mask)
                        guard colors.indices.contains(index) else { throw invalidCompression }
                        destination.storeBytes(of: colors[index], toByteOffset: (y * width + x) * 4, as: UInt32.self)
                    }
                }
                return
            }
            guard mode == 128 || mode >= 130 else { throw invalidCompression }
            let colors = mode == 128 ? [] : try palette(Int(mode) - 128)
            var pixel = 0
            while pixel < area {
                let value: UInt32
                let count: Int
                if mode == 128 {
                    value = try color()
                    count = try run(remaining: area - pixel)
                } else {
                    let entry = try byte()
                    let index = Int(entry & 127)
                    guard colors.indices.contains(index) else { throw invalidCompression }
                    value = colors[index]
                    count = entry & 128 == 0 ? 1 : try run(remaining: area - pixel)
                }
                for index in pixel..<(pixel + count) {
                    destination.storeBytes(of: value, toByteOffset: index * 4, as: UInt32.self)
                }
                pixel += count
            }
        }
        return pixels
    }

    private mutating func byte() throws -> UInt8 {
        guard offset < bytes.count else { throw invalidCompression }
        defer { offset += 1 }
        return bytes.byte(offset)
    }

    private mutating func color() throws -> UInt32 {
        let blue = UInt32(try byte())
        let green = UInt32(try byte())
        let red = UInt32(try byte())
        return (blue | green << 8 | red << 16).littleEndian
    }

    private mutating func palette(_ count: Int) throws -> [UInt32] {
        var colors: [UInt32] = []
        for _ in 0..<count { colors.append(try color()) }
        return colors
    }

    private mutating func run(remaining: Int) throws -> Int {
        var length = 1
        while true {
            let more = Int(try byte())
            length += more
            guard length <= remaining else { throw invalidCompression }
            if more != 255 { return length }
        }
    }
}
