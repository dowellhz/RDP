import CommonCrypto
import CryptoKit
import Foundation
import OSLog
import Security

struct DesktopLogin: Sendable {
    let password: String
    var username: String? = nil
    var remember = false

    func validate() throws {
        guard let username else { return }
        guard !username.isEmpty, !password.isEmpty else {
            throw RemoteError(localized("请输入远端 Mac 的登录账号和密码。"))
        }
        guard [username, password].allSatisfy({ $0.utf8.count < 64 && !$0.utf8.contains(0) }) else {
            throw RemoteError(localized("Mac 屏幕共享认证要求账号和密码各少于 64 个 UTF-8 字节。"))
        }
    }
}

let macLoginLog = Logger(subsystem: "local.remotewindow.viewer", category: "MacLogin")

// Apple's RFB security type 30 negotiates DH, then encrypts two fixed-width fields.
func sendARDLogin(_ login: DesktopLogin, on wire: any RFBTransport) async throws {
    try login.validate()
    guard let username = login.username else { throw RemoteError(localized("缺少远端 Mac 登录账号。")) }
    let header = try await wire.read(4)
    let generator = header.number(as: UInt16.self)
    let length = Int(header.number(2, as: UInt16.self))
    macLoginLog.notice("Received Mac login challenge with \(length, privacy: .public)-byte group")
    guard (128...1024).contains(length) else { throw invalidDHParameters }
    let modulus = try await wire.read(length)
    let peer = try await wire.read(length)
    let group = try DHGroup(modulus: modulus)
    let exponent = try randomData(count: 32)
    let (publicKey, secret) = try group.exchange(generator: generator, peer: peer, exponent: exponent)
    let key = Array(Insecure.MD5.hash(data: secret))
    var credentials = try randomData(count: 128)
    let user = Array(username.utf8) + [0]
    let pass = Array(login.password.utf8) + [0]
    credentials.replaceSubrange(0..<user.count, with: user)
    credentials.replaceSubrange(64..<(64 + pass.count), with: pass)

    var encrypted = Data(count: 128)
    var written = 0
    let status = encrypted.withUnsafeMutableBytes { destination in
        credentials.withUnsafeBytes { source in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                    key, key.count, nil, source.baseAddress, source.count,
                    destination.baseAddress, destination.count, &written)
        }
    }
    guard status == kCCSuccess, written == 128 else { throw RemoteError(localized("无法加密 Mac 登录凭据。")) }
    encrypted.append(publicKey)
    try await wire.send(encrypted)
}

private func randomData(count: Int) throws -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { buffer in
        SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
    }
    guard status == errSecSuccess else { throw RemoteError(localized("无法生成随机认证数据。")) }
    return data
}

private var invalidDHParameters: RemoteError { RemoteError(localized("远端返回了无效的 Mac 账号认证参数。")) }

private struct DHGroup {
    typealias Words = [UInt64]

    let modulus: Words
    let byteCount: Int
    private let reductionFactor: UInt64

    init(modulus raw: Data) throws {
        guard raw.first.map({ $0 >= 128 }) == true, raw.last.map({ $0 & 1 == 1 }) == true else {
            throw invalidDHParameters
        }
        byteCount = raw.count
        let words = Self.words(raw, count: (raw.count + 7) / 8)
        modulus = words
        var inverse: UInt64 = 1
        for _ in 0..<6 { inverse = inverse &* (2 &- words[0] &* inverse) }
        reductionFactor = 0 &- inverse
    }

    func exchange(generator: UInt16, peer: Data, exponent: Data) throws -> (Data, Data) {
        let remote = Self.words(peer, count: modulus.count)
        var limit = modulus
        limit[0] -= 1
        let one = [UInt64(1)] + Words(repeating: 0, count: modulus.count - 1)
        guard generator >= 2,
              one.reversed().lexicographicallyPrecedes(remote.reversed()),
              remote.reversed().lexicographicallyPrecedes(limit.reversed()) else {
            throw invalidDHParameters
        }
        var base = one
        base[0] = UInt64(generator)
        let montgomeryOne = toMontgomery(one)
        let publicKey = power(base, exponent: exponent, one: one, montgomeryOne: montgomeryOne)
        let shared = power(remote, exponent: exponent, one: one, montgomeryOne: montgomeryOne)
        guard one.reversed().lexicographicallyPrecedes(shared.reversed()),
              shared.reversed().lexicographicallyPrecedes(limit.reversed()) else {
            throw invalidDHParameters
        }
        return (serialize(publicKey), serialize(shared))
    }

    private static func words(_ bytes: Data, count: Int) -> Words {
        var output = Words(repeating: 0, count: count)
        for (index, byte) in bytes.reversed().enumerated() {
            output[index / 8] |= UInt64(byte) << ((index % 8) * 8)
        }
        return output
    }

    private func serialize(_ words: Words) -> Data {
        var bytes = Data()
        for word in words.reversed() { bytes.put(word) }
        return Data(bytes.suffix(byteCount))
    }

    private func power(_ normalBase: Words, exponent: Data, one: Words, montgomeryOne: Words) -> Words {
        let base = toMontgomery(normalBase)
        var result = montgomeryOne
        for byte in exponent {
            for bit in (0..<8).reversed() {
                let squared = multiply(result, result)
                let product = multiply(squared, base)
                let mask = UInt64(0) &- UInt64((byte >> bit) & 1)
                for index in result.indices {
                    result[index] = (squared[index] & ~mask) | (product[index] & mask)
                }
            }
        }
        return multiply(result, one)
    }

    private func toMontgomery(_ words: Words) -> Words {
        var result = words
        var difference = Words(repeating: 0, count: modulus.count)
        for _ in 0..<(modulus.count * 64) {
            var carry: UInt64 = 0
            for index in modulus.indices {
                let word = result[index]
                result[index] = (word << 1) | carry
                carry = word >> 63
            }
            reduce(&result, carry: carry, scratch: &difference)
        }
        return result
    }

    // Montgomery multiplication cancels the low word in each iteration before shifting it away.
    private func multiply(_ lhs: Words, _ rhs: Words) -> Words {
        let count = modulus.count
        var accumulator = Words(repeating: 0, count: count + 2)
        for word in rhs {
            addProduct(word, lhs, to: &accumulator)
            addProduct(accumulator[0] &* reductionFactor, modulus, to: &accumulator)
            for index in 0...count { accumulator[index] = accumulator[index + 1] }
            accumulator[count + 1] = 0
        }
        let carry = accumulator[count]
        accumulator.removeLast(2)
        var difference = Words(repeating: 0, count: count)
        reduce(&accumulator, carry: carry, scratch: &difference)
        return accumulator
    }

    private func addProduct(_ factor: UInt64, _ row: Words, to accumulator: inout Words) {
        var carry: UInt64 = 0
        for index in row.indices {
            let product = factor.multipliedFullWidth(by: row[index])
            let (partial, overflow) = product.low.addingReportingOverflow(accumulator[index])
            let (sum, overflowWithCarry) = partial.addingReportingOverflow(carry)
            accumulator[index] = sum
            carry = product.high &+ (overflow ? 1 : 0) &+ (overflowWithCarry ? 1 : 0)
        }
        let (sum, overflow) = accumulator[row.count].addingReportingOverflow(carry)
        accumulator[row.count] = sum
        accumulator[row.count + 1] &+= overflow ? 1 : 0
    }

    private func reduce(_ words: inout Words, carry: UInt64, scratch: inout Words) {
        var borrow: UInt64 = 0
        for index in words.indices {
            let (delta, underflow) = words[index].subtractingReportingOverflow(modulus[index])
            let (difference, underflowWithBorrow) = delta.subtractingReportingOverflow(borrow)
            scratch[index] = difference
            borrow = underflow || underflowWithBorrow ? 1 : 0
        }
        let select = UInt64(0) &- (carry | (borrow ^ 1))
        for index in words.indices {
            words[index] = (words[index] & ~select) | (scratch[index] & select)
        }
    }
}
