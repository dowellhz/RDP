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
        guard !bytes.isEmpty, maximum > 0 else { throw invalidCompression }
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
            defer {
                state.pointee.next_in = nil
                state.pointee.next_out = nil
            }
            var result = Data()
            var scratch = Data(count: min(64 * 1024, maximum + 1))
            repeat {
                let capacity = min(scratch.count, maximum + 1 - result.count)
                let status = scratch.withUnsafeMutableBytes { buffer in
                    state.pointee.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
                    state.pointee.avail_out = UInt32(capacity)
                    let status = inflate(state, Z_SYNC_FLUSH)
                    state.pointee.next_out = nil
                    return status
                }
                let produced = capacity - Int(state.pointee.avail_out)
                guard result.count + produced <= maximum else { throw invalidCompression }
                result.append(contentsOf: scratch.prefix(produced))
                if status == Z_STREAM_END {
                    guard state.pointee.avail_in == 0, inflateReset(state) == Z_OK else { throw invalidCompression }
                    return result
                }
                if status == Z_BUF_ERROR && produced == 0 && state.pointee.avail_in == 0 { return result }
                guard status == Z_OK else { throw invalidCompression }
                if state.pointee.avail_in == 0 && state.pointee.avail_out != 0 { return result }
            } while true
        }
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
