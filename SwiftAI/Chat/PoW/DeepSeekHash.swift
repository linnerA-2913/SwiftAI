import Foundation

/// DeepSeek 网页版的 PoW 哈希（`DeepSeekHashV1`）。
///
/// 它就是 SHA3-256，唯一区别是 Keccak-f[1600] **跳过第 0 轮**（只跑 round 1…23），
/// 其余参数不变（rate 136、padding 0x06…0x80、输出 32 字节）。
/// 因此通用哈希库算不出正确结果，必须自己实现。
///
/// 校验向量（与公开逆向结果一致）：
/// ```
/// input  = "ba086ad9cd785ce30506_1778827137414_111232"
/// output = 25993986747b46f944b3fc95315e841a0d976898b7c2e9f994f3d2b21809288a
/// ```
///
/// 性能要点（这段是「点发送 → 出第一个字」之间唯一的重活）：
/// - 工作区一次分配、循环内复用，不在每个 nonce 上新建数组；
/// - 用裸指针读写，绕开数组边界检查与写时复制判断（Debug 构建下差距极大）；
/// - 搜索空间按 CPU 核数切块并行，任一块命中就整体收手。
enum DeepSeekHash {

    private static let rate = 136
    private static let outputLength = 32

    // MARK: - 对外接口

    /// 计算一个 nonce 的哈希（单线程，供自检使用）。
    static func hash(prefix: String, nonce: Int) -> [UInt8] {
        let workspace = Workspace()
        defer { workspace.free() }
        workspace.reset()
        workspace.write(prefix: Array(prefix.utf8), nonce: nonce)
        workspace.absorbAndPermute(from: 1)
        return workspace.digestBytes()
    }

    /// 标准 SHA3-256，仅用于自检（与 Python `hashlib.sha3_256` 对照）。
    static func sha3_256(_ input: [UInt8]) -> [UInt8] {
        let workspace = Workspace()
        defer { workspace.free() }
        var padded = [UInt8](repeating: 0, count: ((input.count + 1) + rate - 1) / rate * rate)
        for (index, byte) in input.enumerated() { padded[index] = byte }
        padded[input.count] = 0x06
        padded[padded.count - 1] |= 0x80

        workspace.reset()
        var offset = 0
        while offset < padded.count {
            for lane in 0..<(rate / 8) {
                var value: UInt64 = 0
                for byte in 0..<8 {
                    value |= UInt64(padded[offset + lane * 8 + byte]) << (8 * byte)
                }
                workspace.state[lane] ^= value
            }
            workspace.permute(from: 0)
            offset += rate
        }
        return workspace.digestBytes()
    }

    /// 暴力搜索 answer：服务器先选定 `answer ∈ [0, difficulty)`，再下发它的哈希作为 challenge。
    /// - Returns: 命中的 nonce；找不到返回 nil。
    static func solve(salt: String, expireAt: Int, challenge: [UInt8], difficulty: Int) -> Int? {
        guard !challenge.isEmpty else { return nil }
        let prefix = Array("\(salt)_\(expireAt)_".utf8)
        let upperBound = max(difficulty, 1)
        let workers = min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 16)

        if upperBound <= 4_096 || workers == 1 {
            return search(from: 0, to: upperBound, prefix: prefix, challenge: challenge, cancelled: nil)
        }

        let hit = Hit()
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let start = upperBound * worker / workers
            let end = upperBound * (worker + 1) / workers
            if let found = search(from: start, to: end, prefix: prefix,
                                  challenge: challenge, cancelled: { hit.value >= 0 }) {
                hit.claim(found)
            }
        }
        return hit.value >= 0 ? hit.value : nil
    }

    /// 多线程共享的命中结果。
    private final class Hit {
        private let lock = NSLock()
        private var storage = -1

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func claim(_ nonce: Int) {
            lock.lock()
            if storage < 0 { storage = nonce }
            lock.unlock()
        }
    }

    // MARK: - 搜索

    private static func search(
        from lower: Int,
        to upper: Int,
        prefix: [UInt8],
        challenge: [UInt8],
        cancelled: (() -> Bool)?
    ) -> Int? {
        let workspace = Workspace()
        defer { workspace.free() }

        let compareLength = min(challenge.count, outputLength)
        var nonce = lower

        while nonce < upper {
            if nonce & 0x1FF == 0, cancelled?() == true { return nil }

            workspace.reset()
            workspace.write(prefix: prefix, nonce: nonce)
            workspace.absorbAndPermute(from: 1)

            var matched = true
            for index in 0..<compareLength where workspace.digest[index] != challenge[index] {
                matched = false
                break
            }
            if matched { return nonce }
            nonce += 1
        }
        return nil
    }

    // MARK: - 工作区

    /// 一次哈希所需的全部缓冲；每个线程各自持有一份，避免数据竞争。
    private struct Workspace {

        let state = UnsafeMutablePointer<UInt64>.allocate(capacity: 25)
        let block = UnsafeMutablePointer<UInt8>.allocate(capacity: 136)
        let digest = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
        private let scratchB = UnsafeMutablePointer<UInt64>.allocate(capacity: 25)
        private let scratchC = UnsafeMutablePointer<UInt64>.allocate(capacity: 5)

        init() {
            state.initialize(repeating: 0, count: 25)
            block.initialize(repeating: 0, count: 136)
            digest.initialize(repeating: 0, count: 32)
            scratchB.initialize(repeating: 0, count: 25)
            scratchC.initialize(repeating: 0, count: 5)
        }

        func free() {
            state.deallocate()
            block.deallocate()
            digest.deallocate()
            scratchB.deallocate()
            scratchC.deallocate()
        }

        func reset() {
            state.update(repeating: 0, count: 25)
        }

        /// 把 `prefix + nonce` 连同 SHA3 填充写进 136 字节的块里。
        /// 块尾固定，所以只需要清掉 prefix 之后的部分。
        func write(prefix: [UInt8], nonce: Int) {
            let start = prefix.count
            prefix.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    block.update(from: base, count: source.count)
                }
            }
            memset(block + start, 0, 136 - start)

            let digits = digitCount(of: nonce)
            var value = nonce
            var index = start + digits - 1
            while index >= start {
                block[index] = UInt8(48 + value % 10)
                value /= 10
                index -= 1
            }

            block[start + digits] = 0x06
            block[135] |= 0x80
        }

        private func digitCount(of nonce: Int) -> Int {
            if nonce < 10 { return 1 }
            if nonce < 100 { return 2 }
            if nonce < 1_000 { return 3 }
            if nonce < 10_000 { return 4 }
            if nonce < 100_000 { return 5 }
            if nonce < 1_000_000 { return 6 }
            if nonce < 10_000_000 { return 7 }
            if nonce < 100_000_000 { return 8 }
            if nonce < 1_000_000_000 { return 9 }
            return 10
        }

        func absorbAndPermute(from firstRound: Int) {
            for lane in 0..<17 {
                var value: UInt64 = 0
                for byte in 0..<8 {
                    value |= UInt64(block[lane * 8 + byte]) << (8 * byte)
                }
                state[lane] ^= value
            }
            permute(from: firstRound)
        }

        func digestBytes() -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 32)
            for index in 0..<32 { bytes[index] = digest[index] }
            return bytes
        }

        func permute(from firstRound: Int) {
            roundConstants.withUnsafeBufferPointer { constants in
                rotations.withUnsafeBufferPointer { rotation in
                    for round in firstRound..<24 {
                        // θ
                        for x in 0..<5 {
                            scratchC[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20]
                        }
                        for x in 0..<5 {
                            let left = scratchC[(x + 4) % 5]
                            let right = scratchC[(x + 1) % 5]
                            let d = left ^ (right << 1 | right >> 63)
                            state[x] ^= d
                            state[x + 5] ^= d
                            state[x + 10] ^= d
                            state[x + 15] ^= d
                            state[x + 20] ^= d
                        }

                        // ρ + π
                        for x in 0..<5 {
                            for y in 0..<5 {
                                let value = state[x + 5 * y]
                                let amount = rotation[x * 5 + y]
                                let rotated = amount == 0
                                    ? value
                                    : (value << UInt64(amount) | value >> UInt64(64 - amount))
                                scratchB[y + 5 * ((2 * x + 3 * y) % 5)] = rotated
                            }
                        }

                        // χ
                        for y in stride(from: 0, to: 25, by: 5) {
                            for x in 0..<5 {
                                state[y + x] = scratchB[y + x]
                                    ^ ((~scratchB[y + (x + 1) % 5]) & scratchB[y + (x + 2) % 5])
                            }
                        }

                        // ι
                        state[0] ^= constants[round]
                    }
                }
            }

            // 输出：前 32 字节
            for lane in 0..<4 {
                let value = state[lane]
                for byte in 0..<8 {
                    digest[lane * 8 + byte] = UInt8((value >> (8 * byte)) & 0xFF)
                }
            }
        }
    }

    // MARK: - 常量

    private static let roundConstants: [UInt64] = [
        0x0000_0000_0000_0001, 0x0000_0000_0000_8082, 0x8000_0000_0000_808A, 0x8000_0000_8000_8000,
        0x0000_0000_0000_808B, 0x0000_0000_8000_0001, 0x8000_0000_8000_8081, 0x8000_0000_0000_8009,
        0x0000_0000_0000_008A, 0x0000_0000_0000_0088, 0x0000_0000_8000_8009, 0x0000_0000_8000_000A,
        0x0000_0000_8000_808B, 0x8000_0000_0000_008B, 0x8000_0000_0000_8089, 0x8000_0000_0000_8003,
        0x8000_0000_0000_8002, 0x8000_0000_0000_0080, 0x0000_0000_0000_800A, 0x8000_0000_8000_000A,
        0x8000_0000_8000_8081, 0x8000_0000_0000_8080, 0x0000_0000_8000_0001, 0x8000_0000_8000_8008,
    ]

    /// rho 的旋转表，索引 `x * 5 + y`（原实现是 `[x][y]`，这里摊平省一层寻址）。
    private static let rotations: [Int] = [
        0, 36, 3, 41, 18,
        1, 44, 10, 45, 2,
        62, 6, 43, 15, 61,
        28, 55, 25, 21, 56,
        27, 20, 39, 8, 14,
    ]
}

extension Data {
    /// 十六进制字符串 → 字节。
    init?(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
