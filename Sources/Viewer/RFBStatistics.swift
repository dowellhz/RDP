import Foundation

final class RFBStatistics: @unchecked Sendable {
    struct Sample {
        let bitsPerSecond: Double
        let updateRate: Double
        let drawRate: Double
        let processingMilliseconds: Double?
        let encodings: String
    }

    private let lock = NSLock()
    private var started = DispatchTime.now().uptimeNanoseconds
    private var previousBytes = 0
    private var receivedBytes = 0
    private var updates = 0
    private var draws = 0
    private var processing: UInt64 = 0
    private var encodings = Set<Int32>()

    func record(bytes: Int) {
        lock.withLock { receivedBytes = bytes }
    }

    func record(encoding: Int32) {
        _ = lock.withLock { encodings.insert(encoding) }
    }

    func recordFrame(processingNanoseconds: UInt64) {
        lock.withLock {
            updates += 1
            processing += processingNanoseconds
        }
    }

    func recordDraw() {
        lock.withLock { draws += 1 }
    }

    func sample() -> Sample {
        lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            let seconds = max(0.001, Double(now - started) / 1_000_000_000)
            let names: [Int32: String] = [0: "Raw", 1: "CopyRect", 5: "Hextile", 6: "Zlib", 7: "Tight JPEG", 16: "ZRLE"]
            let sample = Sample(bitsPerSecond: Double(receivedBytes - previousBytes) * 8 / seconds,
                                updateRate: Double(updates) / seconds, drawRate: Double(draws) / seconds,
                                processingMilliseconds: updates == 0 ? nil : Double(processing) / Double(updates) / 1_000_000,
                                encodings: encodings.sorted().map { names[$0] ?? String($0) }.joined(separator: localized("、")))
            started = now
            previousBytes = receivedBytes
            updates = 0
            draws = 0
            processing = 0
            return sample
        }
    }
}

// The RFB decoder has one reader. Track time spent waiting on that reader
// independently of the elapsed time spent handling update rectangles.
final class RFBMeteredTransport: RFBTransport {
    private let transport: any RFBTransport
    private(set) var receivedBytes = 0
    private(set) var readNanoseconds: UInt64 = 0

    init(_ transport: any RFBTransport) { self.transport = transport }

    func send(_ data: Data) async throws { try await transport.send(data) }

    func read(_ count: Int) async throws -> Data {
        let started = DispatchTime.now().uptimeNanoseconds
        let data = try await transport.read(count)
        readNanoseconds += DispatchTime.now().uptimeNanoseconds - started
        receivedBytes += data.count
        return data
    }
}
