import Foundation

/// 虚拟时间：`sleep` 只推进时钟，测试不用真等。
final class VirtualClock: @unchecked Sendable {
    private(set) var now = TimeInterval(1_000_000)
    private(set) var slept: TimeInterval = 0

    var driverClock: DriverClock {
        DriverClock(now: { self.now }, sleep: { interval in
            self.now += interval
            self.slept += interval
        })
    }
}

/// 内存里的 SMC：键表、数据类型、错误注入，以及真机实测出来的异步行为。
/// 只在单线程里用；延迟生效的写入在每次读写时按虚拟时间结算。
final class FakeSMC: SMCKeyStore, @unchecked Sendable {
    enum Encoding {
        /// Apple 芯片：4 字节原生字节序 `flt `。
        case float32
        /// 老 Intel：2 字节定点 `fpe2`，2 位小数。
        case fpe2
    }

    struct Fan {
        var minimum: Float
        var maximum: Float
    }

    /// 桥接层对「键不存在」（0x84）和「被拒绝」（0x82）的返回形式。
    static let notFound: Int32 = FanHardwareError.keyNotFoundCode
    static let rejected: Int32 = 0x10082
    static let timeout: Int32 = -536_870_186 // kIOReturnTimeout

    let clock: VirtualClock
    private let encoding: Encoding
    private var keys: [String: FanitoSMCValue] = [:]
    private var pending: [(at: TimeInterval, apply: () -> Void)] = []

    private(set) var writeLog: [(key: String, bytes: [UInt8])] = []
    /// 每次写入尝试的键名，含被注入错误拒绝的。
    private(set) var writeAttempts: [String] = []
    private(set) var readAttempts: [String] = []
    var ignoreNextWrites: [String: Int] = [:]
    var didWrite: ((String) -> Void)?
    var readFailures: [String: Int32] = [:]
    var writeFailures: [String: Int32] = [:]

    /// 写入后多久才读回新值（异步生效），按键名配置；没配置就是立刻生效。
    var writeDelay: [String: TimeInterval] = [:]
    /// Ftst 为 0 时写成手动，多久之后被 macOS 收回成模式 3；nil 表示不收回。
    var reclaimsManualAfter: TimeInterval? = 2
    /// Ftst 置位后，模式键在多久内不认写入（解锁过渡）。
    var unlockTransition: TimeInterval = 0
    /// 模式键永远不认手动（解锁一直不成功）。
    var ignoresManualWrites = false
    /// 写 0 到模式键后多久读回 3（macOS 接管）；nil 表示一直是 0。
    var handsBackToSystemAfter: TimeInterval?
    /// 有的芯片存 `flt ` 目标转速时会换算、量化（M5 Pro 上带小数的目标读回对不上）；nil 表示原样存。
    var storesTarget: ((Float) -> Float)?

    private var forceTestSetAt: TimeInterval?

    private init(fans: [Fan], encoding: Encoding, clock: VirtualClock) {
        self.encoding = encoding
        self.clock = clock
        keys["FNum"] = Self.value([UInt8(fans.count)])
        for (index, fan) in fans.enumerated() {
            keys["F\(index)Mn"] = encode(fan.minimum)
            keys["F\(index)Mx"] = encode(fan.maximum)
            keys["F\(index)Tg"] = encode(0)
        }
    }

    static let defaultFans = [Fan(minimum: 1_200, maximum: 6_000), Fan(minimum: 1_300, maximum: 6_500)]

    /// Apple 芯片：`F%dMd` 模式键 + `Ftst`。
    static func appleSilicon(fans: [Fan] = defaultFans, clock: VirtualClock, forceTest: Bool = true,
                             modeFormat: String = "F%dMd") -> FakeSMC {
        let smc = FakeSMC(fans: fans, encoding: .float32, clock: clock)
        for index in fans.indices { smc.keys[String(format: modeFormat, index)] = value([0]) }
        if forceTest { smc.keys["Ftst"] = value([0]) }
        return smc
    }

    /// 老 Intel：fpe2 编码，只有 `FS! ` 位掩码（2 字节）。
    static func legacyIntel(fans: [Fan] = defaultFans, clock: VirtualClock) -> FakeSMC {
        let smc = FakeSMC(fans: fans, encoding: .fpe2, clock: clock)
        smc.keys["FS! "] = value([0, 0], type: "ui16")
        return smc
    }

    // MARK: SMCKeyStore

    func read(_ name: String) throws -> FanitoSMCValue {
        settle()
        readAttempts.append(name)
        if let code = readFailures[name] { throw FanHardwareError.operation(name, code) }
        guard let value = keys[name] else { throw FanHardwareError.operation(name, Self.notFound) }
        return value
    }

    func write(_ name: String, _ value: FanitoSMCValue) throws {
        settle()
        writeAttempts.append(name)
        if let code = writeFailures[name] { throw FanHardwareError.operation(name, code) }
        guard keys[name] != nil else { throw FanHardwareError.operation(name, Self.notFound) }
        let incoming = Self.bytes(of: value)
        writeLog.append((name, incoming))
        if ignoreNextWrites[name, default: 0] > 0 {
            ignoreNextWrites[name, default: 0] -= 1
            return
        }
        defer { didWrite?(name) }
        if name == "Ftst" {
            schedule(name, incoming) { [self] in
                if incoming.first == 1, forceTestByte != 1 { forceTestSetAt = clock.now }
                store(name, incoming)
            }
        } else if isModeKey(name) {
            writeMode(name, incoming)
        } else {
            var stored = incoming
            if let storesTarget, name.hasSuffix("Tg"), incoming.count == 4 {
                let rpm = storesTarget(incoming.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
                stored = withUnsafeBytes(of: rpm) { Array($0) }
            }
            schedule(name, incoming) { [self] in store(name, stored) }
        }
    }

    // MARK: 测试用访问器

    func setKey(_ name: String, _ bytes: [UInt8], type: String = "ui8 ") {
        keys[name] = Self.value(bytes, type: type)
    }

    func removeKey(_ name: String) { keys[name] = nil }

    /// 当前（结算后）的原始字节。
    func bytes(_ name: String) -> [UInt8] {
        settle()
        return keys[name].map(Self.bytes(of:)) ?? []
    }

    func float(_ name: String) -> Float {
        let raw = bytes(name)
        if raw.count == 4 { return raw.withUnsafeBytes { $0.loadUnaligned(as: Float.self) } }
        return Float(UInt16(raw[0]) << 8 | UInt16(raw[1])) / 4
    }

    func writes(to name: String) -> [[UInt8]] { writeLog.filter { $0.key == name }.map(\.bytes) }

    // MARK: 内部

    private var forceTestByte: UInt8? { keys["Ftst"].flatMap { Self.bytes(of: $0).first } }

    private func isModeKey(_ name: String) -> Bool {
        name.hasPrefix("F") && (name.hasSuffix("Md") || name.hasSuffix("md")) && name.count == 4
    }

    private func writeMode(_ name: String, _ incoming: [UInt8]) {
        let value = incoming.first ?? 0
        if value == 1 {
            if ignoresManualWrites { return }
            // 解锁过渡期内模式键不认写入
            if let set = forceTestSetAt, forceTestByte == 1, clock.now < set + unlockTransition { return }
            let ftstOn = keys["Ftst"] == nil || forceTestByte == 1
            schedule(name, incoming) { [self] in
                store(name, incoming)
                // Ftst=0 时写进去的手动会先被接受，过一阵被 macOS 收回
                if !ftstOn, let delay = reclaimsManualAfter {
                    later(delay) { [self] in store(name, [3]) }
                }
            }
        } else {
            schedule(name, incoming) { [self] in
                store(name, incoming)
                if value == 0, let delay = handsBackToSystemAfter {
                    later(delay) { [self] in store(name, [3]) }
                }
            }
        }
    }

    private func schedule(_ name: String, _ bytes: [UInt8], _ apply: @escaping () -> Void) {
        let delay = writeDelay[name] ?? 0
        if delay == 0 { apply() } else { later(delay, apply) }
    }

    private func later(_ delay: TimeInterval, _ apply: @escaping () -> Void) {
        pending.append((clock.now + delay, apply))
    }

    /// 按时间顺序执行到期的延迟写入。
    private func settle() {
        while let index = pending.indices.filter({ pending[$0].at <= clock.now }).min(by: { pending[$0].at < pending[$1].at }) {
            let item = pending.remove(at: index)
            item.apply()
        }
    }

    private func store(_ name: String, _ bytes: [UInt8]) {
        guard var value = keys[name] else { return }
        withUnsafeMutableBytes(of: &value.bytes) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in bytes.prefix(Int(value.data_size)).enumerated() { buffer[i] = byte }
        }
        keys[name] = value
    }

    private func encode(_ number: Float) -> FanitoSMCValue {
        switch encoding {
        case .float32:
            return Self.value(withUnsafeBytes(of: number) { Array($0) }, type: "flt ")
        case .fpe2:
            let raw = UInt16(number * 4)
            return Self.value([UInt8(raw >> 8), UInt8(raw & 0xff)], type: "fpe2")
        }
    }

    static func value(_ bytes: [UInt8], type: String = "ui8 ") -> FanitoSMCValue {
        var value = FanitoSMCValue()
        value.data_type = type.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
        value.data_size = UInt32(bytes.count)
        withUnsafeMutableBytes(of: &value.bytes) { buffer in
            for (i, byte) in bytes.enumerated() { buffer[i] = byte }
        }
        return value
    }

    static func bytes(of value: FanitoSMCValue) -> [UInt8] {
        withUnsafeBytes(of: value.bytes) { Array($0.prefix(Int(min(value.data_size, 32)))) }
    }
}
