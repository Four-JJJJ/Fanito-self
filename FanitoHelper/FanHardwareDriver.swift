import Foundation
import IOKit
import os
import Synchronization

enum FanHardwareError: LocalizedError {
    case unavailable(Int32)
    case operation(String, Int32, operation: String = "read", stage: String = "preflight")
    case invalidValue(String)
    case unlockTimeout(Int)
    case modeKeyMissing
    /// 解锁被睡眠或交还请求打断，让交还马上执行。
    case interrupted
    /// 这批目标没有覆盖 SMC 报告的所有风扇，只接管一部分不安全。
    case incompleteFanSet(expected: Int, received: Int)
    /// 写了模式 0、清掉 Ftst 后读回仍是手动。
    case handBackRefused(Int)
    /// 交还后 Ftst 一直读回 1，macOS 接不回风扇。
    case forceTestStuck

    // 服务不做本地化：App 按错误码显示自己语言的文案，这里的英文只是兜底。
    var errorDescription: String? {
        switch self {
        case .unavailable(let code):
            "Unable to connect to AppleSMC with privileges (\(code))"
        case .operation(let key, let code, _, _):
            "SMC operation \(key) failed (\(code))"
        case .invalidValue(let key):
            "SMC key \(key) returned invalid data"
        case .unlockTimeout(let fan):
            "Timed out unlocking system mode for fan \(fan + 1)"
        case .modeKeyMissing:
            "This Mac's SMC has no fan mode key (F0Md/F0md/FS!), so manual fan control is unavailable"
        case .interrupted:
            "The fan unlock was interrupted so the fans could be handed back to macOS"
        case .incompleteFanSet(let expected, let received):
            "The request covered \(received) of \(expected) fans; all fans must be set together"
        case .handBackRefused(let fan):
            "Fan \(fan + 1) stayed in manual mode after being handed back to macOS"
        case .forceTestStuck:
            "The SMC kept Ftst set after the hand-back, so macOS can't take the fans back"
        }
    }
}

extension FanHardwareError {
    /// AppleSMC 的「键不存在」（0x84），桥接层返回的形式。
    static let keyNotFoundCode: Int32 = 0x10084

    /// SMC 明确回答键不存在，而不是没答上。
    var isKeyNotFound: Bool {
        if case .operation(_, Self.keyNotFoundCode, _, _) = self { return true }
        return false
    }

    /// SMC 明确拒绝了这次操作（桥接层把 SMC 自己的结果码放在 0x10000 段），
    /// 而不是超时、连接断开这类没答上的情况。
    var isSMCRejection: Bool {
        if case .operation(_, let code, _, _) = self { return UInt32(bitPattern: code) & 0xFFFF_0000 == 0x10000 }
        return false
    }

    /// 发给 App 的结构化形式：只含固定错误码、SMC 键名和数字。
    func controlFailure(durationMS: Int? = nil) -> HelperControlFailure {
        let message = errorDescription ?? ""
        switch self {
        case .unavailable(let code):
            return HelperControlFailure(code: .smcConnectionFailed, resultCode: code, durationMS: durationMS, message: message)
        case .operation(let key, let code, let operation, let stage):
            return HelperControlFailure(code: .smcOperationFailed, smcKey: key, resultCode: code,
                                        durationMS: durationMS, operation: operation, stage: stage, message: message)
        case .invalidValue(let key):
            return HelperControlFailure(code: .smcInvalidValue, smcKey: key, durationMS: durationMS, message: message)
        case .unlockTimeout(let fan):
            return HelperControlFailure(code: .unlockTimeout, fanIndex: fan, durationMS: durationMS, message: message)
        case .modeKeyMissing:
            return HelperControlFailure(code: .modeKeyMissing, durationMS: durationMS, message: message)
        case .interrupted:
            return HelperControlFailure(code: .systemSleeping, durationMS: durationMS, message: message)
        case .incompleteFanSet:
            return HelperControlFailure(code: .invalidRequest, durationMS: durationMS, message: message)
        case .handBackRefused(let fan):
            return HelperControlFailure(code: .handBackRefused, fanIndex: fan, durationMS: durationMS, message: message)
        case .forceTestStuck:
            return HelperControlFailure(code: .handBackRefused, smcKey: "Ftst", durationMS: durationMS, message: message)
        }
    }
}

/// SMC 键的原始读写。服务通过它访问 AppleSMC。
protocol SMCKeyStore: AnyObject {
    func read(_ name: String) throws -> FanitoSMCValue
    func write(_ name: String, _ value: FanitoSMCValue) throws
}

/// 与硬件串行队列独立。无在途调用时不唤醒，前一次迟到的定时事件不能误杀下一次调用。
final class HardwareWatchdog {
    private let state = OSAllocatedUnfairLock(initialState: (deadline: DispatchTime?.none, stopped: false))
    private let wake = DispatchSemaphore(value: 0)
    private let timeout: TimeInterval

    init(timeout: TimeInterval = 10, onTimeout: @escaping @Sendable () -> Void = {
        Logger(subsystem: FanitoService.helperBundleID, category: "driver").fault("SMC call exceeded 10 seconds")
        _exit(EXIT_FAILURE)
    }) {
        self.timeout = timeout
        Thread.detachNewThread { [state, wake] in
            Thread.current.name = "Fanito SMC watchdog"
            while true {
                let current = state.withLock { $0 }
                if current.stopped { return }
                if wake.wait(timeout: current.deadline ?? .distantFuture) == .timedOut {
                    let expired = state.withLock { state in
                        guard let end = state.deadline, end <= .now() else { return false }
                        state.deadline = nil
                        return true
                    }
                    if expired { onTimeout() }
                }
            }
        }
    }

    deinit {
        state.withLock { $0.stopped = true }
        wake.signal()
    }

    func monitor<Result>(_ body: () throws -> Result) rethrows -> Result {
        state.withLock { $0.deadline = .now() + timeout }
        wake.signal()
        defer {
            state.withLock { $0.deadline = nil }
            wake.signal()
        }
        return try body()
    }
}

final class AppleSMCKeyStore: SMCKeyStore {
    private let watchdog = HardwareWatchdog()
    private let abort: UnlockAbort

    init(abort: UnlockAbort) throws {
        self.abort = abort
        let result = watchdog.monitor(fanito_smc_open)
        guard result == 0 else { throw FanHardwareError.unavailable(result) }
    }

    deinit {
        watchdog.monitor(fanito_smc_close)
    }

    func read(_ name: String) throws -> FanitoSMCValue {
        var value = FanitoSMCValue()
        let result = Self.reconnecting({ watchdog.monitor { fanito_smc_read(Self.key(name), &value) } },
                                       reopen: { watchdog.monitor(fanito_smc_reopen) })
        guard result == 0 else { throw FanHardwareError.operation(name, result) }
        return value
    }

    func write(_ name: String, _ value: FanitoSMCValue) throws {
        var value = value
        let result = Self.reconnecting({ watchdog.monitor { fanito_smc_write(Self.key(name), &value) } },
                                       reopen: { watchdog.monitor(fanito_smc_reopen) },
                                       allowRetry: { !abort.isSet })
        guard result == 0 else { throw FanHardwareError.operation(name, result) }
    }

    /// 服务整个生命周期只用一个连接。AppleSMC 把它断开后，之后每次调用都会同样失败，
    /// 所以重开一次再重试。读和风扇写都是幂等的。
    static func reconnecting(_ call: () -> Int32, reopen: () -> Int32, allowRetry: () -> Bool = { true }) -> Int32 {
        let result = call()
        guard isConnectionLost(result), reopen() == 0, allowRetry() else { return result }
        return call()
    }

    /// 表示连接本身没了、而不是 SMC 拒绝的返回码。
    static func isConnectionLost(_ code: Int32) -> Bool {
        switch code {
        case MACH_SEND_INVALID_DEST, MACH_SEND_INVALID_RIGHT, MIG_SERVER_DIED,
             kIOReturnNoDevice, kIOReturnNotOpen, kIOReturnNotAttached, kIOReturnOffline:
            true
        default:
            false
        }
    }

    private static func key(_ string: String) -> UInt32 {
        string.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}

/// 线程安全的「中止解锁」标志：睡眠前、或有交还请求在排队时由别的线程置位，解锁轮询每次循环检查。
final class UnlockAbort: Sendable {
    private let state = Mutex((sleeping: false, pending: 0))

    var isSet: Bool { state.withLock { $0.sleeping || $0.pending > 0 } }

    func set(_ value: Bool) { state.withLock { $0.sleeping = value } }

    func beginHandBack() { state.withLock { $0.pending += 1 } }

    func endHandBack() { state.withLock { $0.pending = max(0, $0.pending - 1) } }
}

/// 驱动用的时钟：解锁和交还都要等 SMC 异步生效，测试里换成虚拟时间就不用真等。
struct DriverClock: Sendable {
    var now: @Sendable () -> TimeInterval
    var sleep: @Sendable (TimeInterval) -> Void

    static let system = DriverClock(now: { ProcessInfo.processInfo.systemUptime }, sleep: { Thread.sleep(forTimeInterval: $0) })
}

/// 仅 root 可用的风扇控制。
///
/// 模式键探测、Float32 编码和 Ftst 解锁重试按业内已验证的做法实现。
final class FanHardwareDriver {
    private static let log = Logger(subsystem: FanitoService.helperBundleID, category: "driver")

    /// 等待 `Ftst` 解锁风扇模式键、等交还读回的时间。
    struct UnlockTiming {
        var settle: TimeInterval
        /// `Ftst` 写入被拒时，直写模式键后要看它稳定保持手动多久；实测会在约 2 秒后被收回。
        var manualHold: TimeInterval = FanControlTiming.directManualModeHold
        var deadline: TimeInterval
        var pollInterval: TimeInterval
        var releaseDeadline: TimeInterval

        static let hardware = UnlockTiming(
            settle: FanControlTiming.manualModeUnlockSettle,
            deadline: FanControlTiming.manualModeUnlockDeadline,
            pollInterval: 0.1,
            releaseDeadline: FanControlTiming.handBackConfirmDeadline
        )
    }

    private let store: SMCKeyStore
    private let unlockTiming: UnlockTiming
    private let clock: DriverClock
    /// 本进程内已确认：`Ftst` 写入被 SMC 拒绝，但直写模式键能保持手动。之后不再写 `Ftst`，也不再等稳定期。
    private var forceTestRejection: FanHardwareError?

    private let abort: UnlockAbort
    /// 驱动内部的写入回滚也可能完成交还，所有退出路径共用这一份状态。
    private(set) var needsAutomaticRestore = false

    convenience init(abort: UnlockAbort = UnlockAbort()) throws {
        try self.init(store: AppleSMCKeyStore(abort: abort), abort: abort)
    }

    init(store: SMCKeyStore, unlockTiming: UnlockTiming = .hardware, clock: DriverClock = .system,
         abort: UnlockAbort = UnlockAbort()) {
        self.store = store
        self.unlockTiming = unlockTiming
        self.clock = clock
        self.abort = abort
    }

    deinit {
        if needsAutomaticRestore { try? restoreAutomatic() }
    }

    private enum ModeControl: String, CaseIterable {
        case lower = "F%dmd"
        case upper = "F%dMd"
        case mask = "FS! "

        func key(_ index: Int) -> String {
            self == .mask ? rawValue : String(format: rawValue, index)
        }
    }

    private struct Target {
        let index: Int
        let rpm: Float
        let encoded: FanitoSMCValue
    }

    /// 读回的目标和写入差多少以内算 SMC 收下，确认和保护共用。目标都是整转，
    /// 不到一转的容差容得下浮点误差，又不会把异步生效前差一转的旧目标当成新的。
    static let targetTolerance: Float = 0.25

    private var capabilities: [String: KeyCapability] = [:]
    private var mode: ModeControl?
    private var owned = Set<Int>()
    private(set) var confirmedTargets: [Int: Float] = [:]
    private(set) var confirmedModes: [Int: Int] = [:]

    private var checkHotspot: ((FanHardwareDriver) throws -> Void)?

    private func checkControl() throws {
        if abort.isSet { throw FanHardwareError.interrupted }
        try checkHotspot?(self)
        // 读取热点期间也可能收到断线或睡眠撤销。
        if abort.isSet { throw FanHardwareError.interrupted }
    }

    private func read(_ key: String, stage: String = "preflight") throws -> FanitoSMCValue {
        let value: FanitoSMCValue
        do {
            value = try store.read(key)
        } catch FanHardwareError.operation(_, let code, _, _) {
            throw FanHardwareError.operation(key, code, operation: "read", stage: stage)
        }
        let type = withUnsafeBytes(of: value.data_type.bigEndian) { String(decoding: $0, as: UTF8.self) }
        guard SensorTables.current.acceptsFan(key: key, type: type, length: Int(value.data_size)) else {
            throw FanHardwareError.invalidValue(key)
        }
        return value
    }

    /// 曾经存在的键突然消失，不足以证明已经交还。
    private func probe(_ key: String, stage: String = "preflight") throws -> FanitoSMCValue? {
        let prior = capabilities[key] ?? .unknown
        do {
            let value = try read(key, stage: stage)
            capabilities[key] = .present
            return value
        } catch let error as FanHardwareError where error.isKeyNotFound && prior != .present {
            capabilities[key] = .absent
            return nil
        } catch {
            if prior != .present { capabilities[key] = .unknown }
            throw error
        }
    }

    private func write(_ key: String, value: FanitoSMCValue, stage: String) throws {
        if stage != "restore" { try checkControl() }
        do {
            try store.write(key, value)
        } catch FanHardwareError.operation(_, let code, _, _) {
            throw FanHardwareError.operation(key, code, operation: "write", stage: stage)
        }
    }

    private func writeByte(_ key: String, _ byte: UInt8, stage: String) throws {
        var value = try read(key, stage: stage)
        value.bytes.0 = byte
        try write(key, value: value, stage: stage)
    }

    private func fanCount() throws -> Int {
        let count = Int(try read("FNum").bytes.0)
        guard (1...FanControlTiming.maximumFanCount).contains(count) else {
            throw FanHardwareError.invalidValue("FNum")
        }
        return count
    }

    private func discoverMode() throws -> ModeControl? {
        for path in ModeControl.allCases {
            if try probe(path.key(0)) != nil { return path }
        }
        return nil
    }

    private static func rpm(_ value: FanitoSMCValue, key: String) throws -> Float {
        let rpm: Float
        if value.data_size == 2 {
            rpm = Float(UInt16(value.bytes.0) << 8 | UInt16(value.bytes.1)) / 4
        } else {
            rpm = withUnsafeBytes(of: value.bytes) { $0.loadUnaligned(as: Float.self) }
        }
        guard rpm.isFinite, rpm >= 0, rpm < 100_000 else { throw FanHardwareError.invalidValue(key) }
        return rpm
    }

    private func readRPM(_ key: String, stage: String = "preflight") throws -> Float {
        try Self.rpm(read(key, stage: stage), key: key)
    }

    private func preflight(_ index: Int, requested: Float) throws -> Target {
        let low = try readRPM("F\(index)Mn")
        let high = try readRPM("F\(index)Mx")
        let key = "F\(index)Tg"
        var value = try read(key)
        _ = try Self.rpm(value, key: key)
        guard low < high, requested.isFinite, requested >= 0 else {
            throw FanHardwareError.invalidValue("F\(index)Mn")
        }
        var rpm = min(max(requested, low), high)
        if value.data_size == 2 {
            guard high <= Float(UInt16.max) / 4 else { throw FanHardwareError.invalidValue(key) }
            let lower = (low * 4).rounded(.up)
            let upper = (high * 4).rounded(.down)
            guard lower <= upper else { throw FanHardwareError.invalidValue(key) }
            let raw = UInt16(min(max((rpm * 4).rounded(), lower), upper))
            value.bytes.0 = UInt8(raw >> 8)
            value.bytes.1 = UInt8(truncatingIfNeeded: raw)
            rpm = Float(raw) / 4
        } else {
            // M5 Pro 存目标时会量化，带小数的转速读回对不上；只写范围内的整转
            rpm = min(max(rpm.rounded(), low.rounded(.up)), high.rounded(.down))
            withUnsafeMutableBytes(of: &value.bytes) { $0.storeBytes(of: rpm, as: Float.self) }
        }
        return Target(index: index, rpm: rpm, encoded: value)
    }

    func setTargets(
        _ rpmByFan: [Int: Float],
        beforeWrite: (_ mode: String, _ targets: [Int: Float]) throws -> Void = { _, _ in },
        checkHotspot: ((FanHardwareDriver) throws -> Void)? = nil
    ) throws {
        self.checkHotspot = checkHotspot
        defer { self.checkHotspot = nil }
        try checkControl()
        let count = try fanCount()
        let indexes = Set(0..<count)
        guard Set(rpmByFan.keys) == indexes else {
            throw FanHardwareError.incompleteFanSet(expected: count, received: rpmByFan.count)
        }
        guard let path = try discoverMode() else { throw FanHardwareError.modeKeyMissing }
        if needsAutomaticRestore, mode != path || owned != indexes { throw FanHardwareError.modeKeyMissing }
        if path != .mask {
            for index in 1..<count { _ = try read(path.key(index)) }
        }
        let hasForceTest = try probe("Ftst") != nil
        let batch = try rpmByFan.sorted { $0.key < $1.key }.map { try preflight($0.key, requested: $0.value) }
        try checkControl()
        try beforeWrite(path.rawValue, Dictionary(uniqueKeysWithValues: batch.map { ($0.index, $0.rpm) }))
        mode = path
        owned = indexes
        confirmedTargets = [:]
        confirmedModes = [:]
        needsAutomaticRestore = true
        do {
            if path == .mask { try acquireMask(indexes) }
            for target in batch {
                try checkControl()
                if path != .mask {
                    try enableManualMode(fan: target.index, key: path.key(target.index), hasForceTest: hasForceTest)
                }
                try write("F\(target.index)Tg", value: target.encoded, stage: "target")
            }
            try confirm(batch, path: path)
        } catch {
            do {
                try restoreAutomatic()
            } catch let rollback {
                Self.log.error("Rollback failed: \(rollback.localizedDescription, privacy: .public)")
            }
            throw error
        }
    }

    /// 以同一轮读回为准，避免最后一扇解锁时第一扇已被系统收回。
    private func confirm(_ batch: [Target], path: ModeControl) throws {
        let deadline = clock.now() + unlockTiming.releaseDeadline
        while true {
            try checkControl()
            var mismatch: String?
            for target in batch {
                let index = target.index
                let key = "F\(index)Tg"
                let actual = try read(key, stage: "target")
                let rpm = try Self.rpm(actual, key: key)
                let mode = try readMode(path, index: index, stage: "mode")
                confirmedModes[index] = mode
                confirmedTargets[index] = rpm
                if actual.data_type != target.encoded.data_type || abs(rpm - target.rpm) > Self.targetTolerance {
                    mismatch = key
                }
                if mode != 1 { mismatch = path.key(index) }
            }
            try checkControl()
            guard let mismatch else { return }
            guard clock.now() < deadline else {
                // 留下写入和读回的原值，新芯片存目标的方式不同时能直接对照
                let detail = batch.map {
                    "F\($0.index) wrote \($0.rpm) read \(confirmedTargets[$0.index] ?? .nan) mode \(confirmedModes[$0.index] ?? -1)"
                }.joined(separator: "; ")
                Self.log.error("\(mismatch, privacy: .public) not confirmed: \(detail, privacy: .public)")
                throw FanHardwareError.invalidValue(mismatch)
            }
            clock.sleep(unlockTiming.pollInterval)
        }
    }

    private static func mask(_ value: FanitoSMCValue) -> UInt32 {
        withUnsafeBytes(of: value.bytes) { bytes in
            bytes.prefix(Int(value.data_size)).reduce(0) { ($0 << 8) | UInt32($1) }
        }
    }

    private func updateMask(_ indexes: Set<Int>, manual: Bool) throws {
        let stage = manual ? "mode" : "restore"
        let key = ModeControl.mask.rawValue
        var value = try read(key, stage: stage)
        let bits = indexes.reduce(UInt32(0)) { $0 | (1 << $1) }
        let mask = Self.mask(value)
        let updated = manual ? mask | bits : mask & ~bits
        let width = Int(value.data_size)
        withUnsafeMutableBytes(of: &value.bytes) { bytes in
            for offset in 0..<width {
                bytes[offset] = UInt8(truncatingIfNeeded: updated >> ((width - offset - 1) * 8))
            }
        }
        try write(key, value: value, stage: stage)
    }

    private func acquireMask(_ indexes: Set<Int>) throws {
        let deadline = clock.now() + unlockTiming.deadline
        let bits = indexes.reduce(UInt32(0)) { $0 | (1 << $1) }
        repeat {
            try updateMask(indexes, manual: true)
            let retry = min(deadline, clock.now() + unlockTiming.releaseDeadline)
            repeat {
                try checkControl()
                if Self.mask(try read(ModeControl.mask.rawValue, stage: "mode")) & bits == bits { return }
                clock.sleep(unlockTiming.pollInterval)
            } while clock.now() < retry
        } while clock.now() < deadline
        throw FanHardwareError.invalidValue(ModeControl.mask.rawValue)
    }

    private func readMode(_ path: ModeControl, index: Int, stage: String) throws -> Int {
        let value = try read(path.key(index), stage: stage)
        if path == .mask { return Int((Self.mask(value) >> index) & 1) }
        return Int(value.bytes.0)
    }

    func protectionReading(fan index: Int) -> FanObservation {
        let mode = (mode ?? (try? discoverMode())).flatMap { try? readMode($0, index: index, stage: "mode") }
        return FanObservation(mode: mode, target: try? readRPM("F\(index)Tg"), actual: try? readRPM("F\(index)Ac"))
    }

    func protectionValue(_ key: String) -> FanitoSMCValue? {
        try? store.read(key)
    }

    /// 交还按启动记录里的集合和路径执行，不能把其他持有者的位一起清掉。
    func restoreAutomatic(owned: Set<Int>, mode: String) throws {
        guard let path = ModeControl(rawValue: mode), !owned.isEmpty,
              owned.allSatisfy({ (0..<FanControlTiming.maximumFanCount).contains($0) }) else {
            throw FanHardwareError.modeKeyMissing
        }
        self.mode = path
        self.owned = owned
        try restoreAutomatic()
    }

    func restoreAutomatic() throws {
        needsAutomaticRestore = true
        confirmedModes = [:]
        if owned.isEmpty { owned = Set(0..<(try fanCount())) }
        if mode == nil { mode = try discoverMode() }
        let path = mode
        var errors = [Int: Error]()
        var forceError: Error?
        var pending = owned
        for attempt in 0..<2 {
            if attempt > 0 { clock.sleep(unlockTiming.settle) }
            if let path {
                if path == .mask {
                    do { try updateMask(pending, manual: false) } catch {
                        for index in pending { errors[index] = error }
                    }
                } else {
                    for index in pending.sorted() {
                        do { try writeByte(path.key(index), 0, stage: "restore") }
                        catch { errors[index] = error }
                    }
                }
            }
            if attempt == 0 {
                do {
                    if try probe("Ftst", stage: "restore") != nil {
                        try writeByte("Ftst", 0, stage: "restore")
                    }
                } catch { forceError = error }
            }
            guard let path else { break }
            let deadline = clock.now() + unlockTiming.releaseDeadline
            repeat {
                for index in pending.sorted() {
                    do {
                        let value = try readMode(path, index: index, stage: "restore")
                        confirmedModes[index] = value
                        if value == 0 || value == 3 { pending.remove(index) }
                    } catch {
                        confirmedModes[index] = nil
                        errors[index] = error
                    }
                }
                if pending.isEmpty || clock.now() >= deadline { break }
                clock.sleep(unlockTiming.pollInterval)
            } while true
            if pending.isEmpty { break }
        }

        // Ftst 和模式均已读回，才允许清对应目标。否则风扇仍可能处于手动。
        if capabilities["Ftst"] != .absent {
            let deadline = clock.now() + unlockTiming.releaseDeadline
            while (try? read("Ftst", stage: "restore").bytes.0) != 0 {
                if clock.now() >= deadline { throw forceError ?? FanHardwareError.forceTestStuck }
                clock.sleep(unlockTiming.pollInterval)
            }
        }
        if path == nil {
            guard capabilities["Ftst"] == .present else { throw FanHardwareError.modeKeyMissing }
        } else {
            for index in owned.subtracting(pending).sorted() {
                let key = "F\(index)Tg"
                do {
                    var value = try read(key, stage: "restore")
                    withUnsafeMutableBytes(of: &value.bytes) { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
                    try write(key, value: value, stage: "restore")
                } catch {
                    Self.log.error("Could not clear target for released fan \(index)")
                }
            }
            if let index = pending.min() { throw errors[index] ?? FanHardwareError.handBackRefused(index) }
        }
        mode = nil
        owned = []
        needsAutomaticRestore = false
    }

    /// Ftst 写入后存在解锁过渡；已置位时不能重复写，否则会重新开始计时。
    private func enableManualMode(fan index: Int, key: String, hasForceTest: Bool) throws {
        guard hasForceTest else {
            try writeByte(key, 1, stage: "mode")
            return
        }
        if let rejection = forceTestRejection {
            if try read(key, stage: "mode").bytes.0 == 1 { return }
            guard try holdsManualMode(key: key) else {
                forceTestRejection = nil
                throw rejection
            }
            return
        }
        if try read("Ftst", stage: "mode").bytes.0 != 1 {
            do {
                try writeByte("Ftst", 1, stage: "mode")
            } catch let error as FanHardwareError where error.isSMCRejection {
                guard case .operation(_, _, "write", _) = error, try holdsManualMode(key: key) else { throw error }
                forceTestRejection = error
                Self.log.notice("Ftst refused; confirmed direct manual mode")
                return
            }
            clock.sleep(unlockTiming.settle)
        }

        let deadline = clock.now() + unlockTiming.deadline
        var lastRejection: FanHardwareError?
        while clock.now() < deadline {
            try checkControl()
            if try read("Ftst", stage: "mode").bytes.0 == 1 {
                do {
                    try writeByte(key, 1, stage: "mode")
                    if try read(key, stage: "mode").bytes.0 == 1 { return }
                    lastRejection = nil
                } catch let error as FanHardwareError where error.isSMCRejection {
                    guard case .operation(_, _, "write", _) = error else { throw error }
                    lastRejection = error
                }
            }
            clock.sleep(unlockTiming.pollInterval)
        }
        throw lastRejection ?? FanHardwareError.unlockTimeout(index)
    }

    /// 只在明确拒绝写 Ftst 时直写模式键，必须连续保持手动整个观察期。
    private func holdsManualMode(key: String) throws -> Bool {
        try writeByte(key, 1, stage: "mode")
        let deadline = clock.now() + unlockTiming.deadline
        while try read(key, stage: "mode").bytes.0 != 1 {
            try checkControl()
            guard clock.now() < deadline else { return false }
            clock.sleep(unlockTiming.pollInterval)
        }
        let end = clock.now() + unlockTiming.manualHold
        while clock.now() < end {
            try checkControl()
            clock.sleep(unlockTiming.pollInterval)
            if try read(key, stage: "mode").bytes.0 != 1 { return false }
        }
        return true
    }
}
