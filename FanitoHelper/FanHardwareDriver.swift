import Foundation
import IOKit
import os

enum FanHardwareError: LocalizedError {
    case unavailable(Int32)
    case operation(String, Int32)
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
        case .operation(let key, let code):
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
        if case .operation(_, Self.keyNotFoundCode) = self { return true }
        return false
    }

    /// SMC 明确拒绝了这次操作（桥接层把 SMC 自己的结果码放在 0x10000 段），
    /// 而不是超时、连接断开这类没答上的情况。
    var isSMCRejection: Bool {
        if case .operation(_, let code) = self { return UInt32(bitPattern: code) & 0xFFFF_0000 == 0x10000 }
        return false
    }

    /// 发给 App 的结构化形式：只含固定错误码、SMC 键名和数字。
    func controlFailure(durationMS: Int? = nil) -> HelperControlFailure {
        let message = errorDescription ?? ""
        switch self {
        case .unavailable(let code):
            return HelperControlFailure(code: .smcConnectionFailed, resultCode: code, durationMS: durationMS, message: message)
        case .operation(let key, let code):
            return HelperControlFailure(code: .smcOperationFailed, smcKey: key, resultCode: code,
                                        durationMS: durationMS, message: message)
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

final class AppleSMCKeyStore: SMCKeyStore {
    init() throws {
        let result = fanito_smc_open()
        guard result == 0 else { throw FanHardwareError.unavailable(result) }
    }

    deinit {
        fanito_smc_close()
    }

    func read(_ name: String) throws -> FanitoSMCValue {
        var value = FanitoSMCValue()
        let result = Self.reconnecting({ fanito_smc_read(Self.key(name), &value) }, reopen: fanito_smc_reopen)
        guard result == 0 else { throw FanHardwareError.operation(name, result) }
        return value
    }

    func write(_ name: String, _ value: FanitoSMCValue) throws {
        var value = value
        let result = Self.reconnecting({ fanito_smc_write(Self.key(name), &value) }, reopen: fanito_smc_reopen)
        guard result == 0 else { throw FanHardwareError.operation(name, result) }
    }

    /// 服务整个生命周期只用一个连接。AppleSMC 把它断开后，之后每次调用都会同样失败，
    /// 所以重开一次再重试。读和风扇写都是幂等的。
    static func reconnecting(_ call: () -> Int32, reopen: () -> Int32) -> Int32 {
        let result = call()
        guard isConnectionLost(result), reopen() == 0 else { return result }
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
final class UnlockAbort: @unchecked Sendable {
    private let lock = NSLock()
    private var sleeping = false
    /// 已收到、还没开始执行的交还请求数。
    private var pendingHandBacks = 0

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return sleeping || pendingHandBacks > 0
    }

    func set(_ value: Bool) {
        lock.lock(); sleeping = value; lock.unlock()
    }

    func beginHandBack() {
        lock.lock(); pendingHandBacks += 1; lock.unlock()
    }

    func endHandBack() {
        lock.lock(); pendingHandBacks = max(0, pendingHandBacks - 1); lock.unlock()
    }
}

/// 驱动用的时钟：解锁和交还都要等 SMC 异步生效，测试里换成虚拟时间就不用真等。
struct DriverClock {
    var now: () -> Date
    var sleep: (TimeInterval) -> Void

    static let system = DriverClock(now: { Date() }, sleep: { Thread.sleep(forTimeInterval: $0) })
}

/// 一个风扇写入前需要的硬件参数。
struct HardwareFanLimits {
    let index: Int
    let minimum: Float
    let maximum: Float
}

/// 仅 root 可用的风扇控制。
///
/// 模式键探测、Float32 编码和 Ftst 解锁重试按业内已验证的做法实现。
final class FanHardwareDriver {
    private static let log = Logger(subsystem: FanitoService.helperBundleID, category: "driver")

    /// 这台 Mac 切换风扇「系统 / 手动」控制的方式。
    private enum ModeControl: Equatable {
        /// Apple 芯片和较新的 Intel：每个风扇一个模式字节（`F0Md` / `F0md`）。
        case perFan(String)
        /// 较老的 Intel：`FS! ` 是位掩码，第 N 位为 1 表示第 N 个风扇强制手动。
        case forceMask
    }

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

    static let forceMaskKey = "FS! "
    private static let perFanFormats = ["F%dmd", "F%dMd"]
    private let store: SMCKeyStore
    private let unlockTiming: UnlockTiming
    private let clock: DriverClock
    /// 驱动打开时探测，常常是唤醒后几秒、SMC 还很慢的时候。只保留找到的键；
    /// 探测失败会在下一次请求时重试，不会一直坏到服务重启。
    private var probedModeControl: ModeControl?
    private var probedForceTest = false
    /// 本进程内已确认：`Ftst` 写入被 SMC 拒绝，但直写模式键能保持手动。之后不再写 `Ftst`，也不再等稳定期。
    private var forceTestRejection: FanHardwareError?
    private static let rejectionLogged = OSAllocatedUnfairLock(initialState: false)

    private let abort: UnlockAbort
    /// 驱动内部的写入回滚也可能完成交还，所有退出路径共用这一份状态。
    private(set) var needsAutomaticRestore = false

    convenience init(abort: UnlockAbort = UnlockAbort()) throws {
        try self.init(store: AppleSMCKeyStore(), abort: abort)
    }

    init(store: SMCKeyStore, unlockTiming: UnlockTiming = .hardware, clock: DriverClock = .system,
         abort: UnlockAbort = UnlockAbort()) {
        self.store = store
        self.unlockTiming = unlockTiming
        self.clock = clock
        self.abort = abort
        probedModeControl = try? FanHardwareDriver.detectModeControl(in: store)
        _ = probeForceTest()
    }

    /// 只有 SMC 明确说所有模式键都不存在时才返回 nil；其他读取失败都会抛出，
    /// 这样一次慢回答不会被当成永久限制。
    private func modeControl() throws -> ModeControl? {
        if let probedModeControl { return probedModeControl }
        probedModeControl = try Self.detectModeControl(in: store)
        return probedModeControl
    }

    /// 反复读 `Ftst`，直到找到过一次为止。M3 / M4 需要它解锁，是否需要由运行时探测决定。
    private func probeForceTest() -> Bool {
        if !probedForceTest {
            probedForceTest = (try? store.read("Ftst")) != nil
        }
        return probedForceTest
    }

    deinit {
        // 退出交还失败时，在关闭 SMC 连接前再试一次。
        if needsAutomaticRestore { try? restoreAutomatic() }
    }

    private func fanCount() throws -> Int {
        let countValue = try store.read("FNum")
        let count = Int(Self.bytes(of: countValue).first ?? 0)
        guard (1...FanControlTiming.maximumFanCount).contains(count) else {
            throw FanHardwareError.invalidValue("FNum")
        }
        return count
    }

    /// 读取指定风扇的最低 / 最高转速；序号超出风扇数量时抛错。
    func limits(of indexes: [Int]) throws -> [HardwareFanLimits] {
        let count = try fanCount()
        return try indexes.map { index in
            guard (0..<count).contains(index) else { throw FanHardwareError.invalidValue("F\(index)Mn") }
            return HardwareFanLimits(
                index: index,
                minimum: try readFloat("F\(index)Mn"),
                maximum: try readFloat("F\(index)Mx")
            )
        }
    }

    /// 按风扇下发目标转速：每个风扇切到手动并写入（限制在它自己的最低 / 最高转速内）。
    /// 必须覆盖 SMC 报告的全部风扇：App 那边某个风扇读数缺了时，只接管另一个会被当成整机在控制。
    func setTargets(_ rpmByFan: [Int: Float]) throws {
        let count = try fanCount()
        guard Set(rpmByFan.keys) == Set(0..<count) else {
            throw FanHardwareError.incompleteFanSet(expected: count, received: rpmByFan.count)
        }
        let limits = try limits(of: rpmByFan.keys.sorted())
        needsAutomaticRestore = true
        do {
            for fan in limits {
                let rpm = rpmByFan[fan.index] ?? fan.minimum
                try enableManualMode(fan: fan.index)
                try writeFloat("F\(fan.index)Tg", value: min(max(rpm, fan.minimum), fan.maximum))
            }
        } catch {
            // 多个风扇只切了一半不安全，整机回滚；回滚失败也记下来，App 会接着请求交还
            do {
                try restoreAutomatic()
            } catch let rollback {
                Self.log.error("Rollback after a failed write did not finish: \(rollback.localizedDescription, privacy: .public)")
            }
            throw error
        }
    }

    /// 交还 macOS：写模式 0、清掉 Ftst，再轮询读回，确认每个风扇都退出了手动才算成功。
    /// SMC 的切换是异步的，写完立刻读回仍是手动，不能据此判失败（以前就因此每次都报交还失败）。
    /// 成败以最终读回的硬件状态为准：中途某次写入出错、但读回已确认交还时不算失败，写入的错误只用来说明没交还的原因。
    func restoreAutomatic() throws {
        // 新进程也可能受托交还上次遗留的手动状态。确认读回之前保留兜底。
        needsAutomaticRestore = true
        let count = try fanCount()

        var probeError: Error?
        let (modes, modesAreGuessed) = restorableModes(&probeError)
        // Intel 老机型：释放 FS! 强制位
        var maskWriteError: Error?
        if modes.contains(.forceMask) {
            do {
                try writeBytes(Self.forceMaskKey, bytes: [0, 0])
            } catch {
                if !modesAreGuessed { maskWriteError = error }
            }
        }
        var writeErrors: [Int: Error] = [:]
        for index in 0..<count {
            if let error = clearPerFanModes(of: index, in: modes) { writeErrors[index] = error }
        }
        // Ftst 还置位时 macOS 不会接管，也可能拒绝写回 0
        var forceTestWriteError: Error?
        if probeForceTest() {
            do { try writeBytes("Ftst", bytes: [0]) } catch { forceTestWriteError = error }
        }
        var stillManual = waitForRelease(of: Array(0..<count), modes: modes)
        // 写 0 被拒或被悄悄忽略的风扇：Ftst 已经清掉，再写一次 0 再等一轮
        if !stillManual.isEmpty {
            clock.sleep(unlockTiming.settle)
            for index in stillManual { _ = clearPerFanModes(of: index, in: modes) }
            stillManual = waitForRelease(of: stillManual, modes: modes)
        }
        // 只给确认退出手动的风扇清目标；还在手动的保持原目标，绝不压到最低或清零，否则热的时候风扇不转。
        // 已退出手动的风扇目标由 macOS 自己改写（实测交还后读到 macOS 写的 1350 / 1458），清不掉不算交还失败
        for index in 0..<count where !stillManual.contains(index) {
            do {
                try writeFloat("F\(index)Tg", value: 0)
            } catch {
                Self.log.error("Clearing fan \(index) target after hand-back failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        var errors = FirstError()
        for index in stillManual {
            Self.log.error("Fan \(index) stayed in manual mode after hand-back; keeping its target")
            errors.note(writeErrors[index] ?? maskWriteError ?? FanHardwareError.handBackRefused(index))
        }
        // Ftst 的清除也是异步生效的：读回 0 之前接着来的接管会看到 1 而跳过解锁，随后又被 macOS 收回
        if probeForceTest(), !waitForForceTestCleared() {
            Self.log.error("Ftst stayed set after hand-back")
            errors.note(forceTestWriteError ?? FanHardwareError.forceTestStuck)
        }
        // 模式键是猜的又没能确认交还时，把探测失败的原因一起报出去
        if !stillManual.isEmpty, let probeError { errors.note(probeError) }
        if let error = errors.first { throw error }
        needsAutomaticRestore = false
    }

    /// 轮询读回 Ftst，到期限前变成 0 返回 true。
    private func waitForForceTestCleared() -> Bool {
        let deadline = clock.now().addingTimeInterval(unlockTiming.releaseDeadline)
        while true {
            if readByte("Ftst") == 0 { return true }
            if clock.now() >= deadline { return false }
            clock.sleep(unlockTiming.pollInterval)
        }
    }

    /// 轮询读回，返回到期限仍没退出手动的风扇。
    private func waitForRelease(of fans: [Int], modes: [ModeControl]) -> [Int] {
        var pending = fans
        let deadline = clock.now().addingTimeInterval(unlockTiming.releaseDeadline)
        while true {
            pending = pending.filter { !exitedManual(fan: $0, modes: modes) }
            if pending.isEmpty || clock.now() >= deadline { return pending }
            clock.sleep(unlockTiming.pollInterval)
        }
    }

    /// 记下第一个没交还的原因。
    private struct FirstError {
        private(set) var first: Error?

        mutating func note(_ error: Error) {
            if first == nil { first = error }
        }
    }

    /// 探测到的模式控制方式；探测失败时返回所有可能的键，
    /// 这台 Mac 没有的键写入会无害地失败，也不上报。
    private func restorableModes(_ probeError: inout Error?) -> (modes: [ModeControl], guessed: Bool) {
        do {
            return (try modeControl().map { [$0] } ?? [], false)
        } catch {
            probeError = error
            return (Self.perFanFormats.map(ModeControl.perFan) + [.forceMask], true)
        }
    }

    /// 读回确认这个风扇已不在手动：模式键是 0 或 3，或 `FS!` 的对应位已清。
    /// 一个键都读不到时无法确认，按未退出处理；这台机器本来就没有模式键时没有手动可退。
    private func exitedManual(fan index: Int, modes: [ModeControl]) -> Bool {
        if modes.isEmpty { return true }
        var sawKey = false
        for mode in modes {
            switch mode {
            case .perFan(let format):
                guard let value = try? store.read(String(format: format, index)) else { continue }
                sawKey = true
                if !Self.macOSHoldsFan(mode: Self.bytes(of: value).first) { return false }
            case .forceMask:
                guard let value = try? store.read(Self.forceMaskKey) else { continue }
                sawKey = true
                if Self.forceMask(from: value) & (1 << UInt16(index)) != 0 { return false }
            }
        }
        return sawKey
    }

    /// 给每个风扇的模式键写 0，返回最后一次被拒绝的错误。
    private func clearPerFanModes(of index: Int, in modes: [ModeControl]) -> Error? {
        var refusal: Error?
        for case .perFan(let format) in modes {
            do {
                try writeBytes(String(format: format, index), bytes: [0])
            } catch {
                refusal = error
            }
        }
        return refusal
    }

    /// 模式 0 是自动；模式 3 是 Apple 芯片上 macOS 持有风扇时的系统状态；
    /// 模式 1 是手动，模式 2 是旧机型的强制值，都不算已交还。
    private static func macOSHoldsFan(mode: UInt8?) -> Bool {
        mode == 0 || mode == 3
    }

    /// 把风扇切到手动。有 Ftst 的机器（Apple 芯片）上，Ftst 没置位时写手动会先被接受，
    /// 约 2 秒后又被 macOS 收回（模式 3），风扇不跟目标走；所以只有 Ftst 已是 1、读回也是手动才算成功，
    /// 否则先置位 Ftst，再轮询写入直到读回是手动。
    private func enableManualMode(fan index: Int) throws {
        guard let modeControl = try self.modeControl() else { throw FanHardwareError.modeKeyMissing }
        if case .forceMask = modeControl {
            try setMode(fan: index, manual: true)
            return
        }
        let key = modeKey(index, in: modeControl) ?? ""
        guard probeForceTest() else {
            // 没有 Ftst 的机器：写入的真实 SMC 错误原样报给 App（0x10082 等才识别得出被锁定）
            try writeBytes(key, bytes: [1])
            return
        }
        if let rejection = forceTestRejection {
            // 模式键读回仍是手动就直接用；被收回或已交还才重新直写并观察稳定期
            if readByte(key) == 1 { return }
            guard try holdsManualMode(key: key) else {
                forceTestRejection = nil
                throw rejection
            }
            return
        }
        if readByte("Ftst") == 1, (try? writeBytes(key, bytes: [1])) != nil, readByte(key) == 1 {
            return
        }

        let unlockStart = clock.now()
        // 前一个风扇已经置位过就不再写：重复置位可能让 SMC 的解锁过渡重新开始
        if readByte("Ftst") != 1 {
            do {
                try writeBytes("Ftst", bytes: [1])
            } catch let error as FanHardwareError where error.isSMCRejection {
                // 这代 SMC 不让写 Ftst：只能直写模式键，并确认它不会像 Ftst=0 时那样被收回
                let firstTime = Self.rejectionLogged.withLock { logged in
                    defer { logged = true }
                    return !logged
                }
                if firstTime {
                    Self.log.notice("Ftst write was rejected by the SMC; trying a direct manual mode write for fan \(index)")
                }
                guard try holdsManualMode(key: key) else { throw error }
                forceTestRejection = error
                return
            }
            clock.sleep(unlockTiming.settle)
        }

        let deadline = clock.now().addingTimeInterval(unlockTiming.deadline)
        while clock.now() < deadline {
            // 要睡眠或有交还在排队：马上放弃，让交还先执行
            if abort.isSet { throw FanHardwareError.interrupted }
            // Ftst 的置位也是异步生效的：读回 1 之前写进去的手动会被接受，约 2 秒后又被 macOS 收回
            if readByte("Ftst") == 1, (try? writeBytes(key, bytes: [1])) != nil, readByte(key) == 1 {
                let elapsed = clock.now().timeIntervalSince(unlockStart)
                Self.log.notice("Fan \(index) manual mode needed Ftst unlock: \(elapsed, format: .fixed(precision: 2))s")
                return
            }
            clock.sleep(unlockTiming.pollInterval)
        }
        Self.log.error("Fan \(index) manual mode unlock timed out")
        throw FanHardwareError.unlockTimeout(index)
    }

    /// 直写模式键为手动，读回确认后再观察一个稳定期，期间一直是手动才算成功。
    private func holdsManualMode(key: String) throws -> Bool {
        // 模式键自己的写入错误要原样抛出，不能被当成 Ftst 的问题
        try writeBytes(key, bytes: [1])
        // 模式写入是异步生效的：先限时轮询到读回手动，再开始稳定期计时
        let deadline = clock.now().addingTimeInterval(unlockTiming.deadline)
        while readByte(key) != 1 {
            if abort.isSet { throw FanHardwareError.interrupted }
            guard clock.now() < deadline else { return false }
            clock.sleep(unlockTiming.pollInterval)
        }
        let end = clock.now().addingTimeInterval(unlockTiming.manualHold)
        while clock.now() < end {
            if abort.isSet { throw FanHardwareError.interrupted }
            clock.sleep(unlockTiming.pollInterval)
            if readByte(key) != 1 { return false }
        }
        return true
    }

    /// 读一个单字节键；读不到为 nil。
    private func readByte(_ key: String) -> UInt8? {
        (try? store.read(key)).flatMap { Self.bytes(of: $0).first }
    }

    private func modeKey(_ index: Int, in modeControl: ModeControl?) -> String? {
        guard case .perFan(let format) = modeControl else { return nil }
        return String(format: format, index)
    }

    private func setMode(fan index: Int, manual: Bool) throws {
        let modeControl = try self.modeControl()
        switch modeControl {
        case .perFan:
            try writeBytes(modeKey(index, in: modeControl) ?? "", bytes: [manual ? 1 : 0])
        case .forceMask:
            var mask = Self.forceMask(from: try store.read(Self.forceMaskKey))
            let bit = UInt16(1) << UInt16(index)
            mask = manual ? (mask | bit) : (mask & ~bit)
            try writeBytes(Self.forceMaskKey, bytes: [UInt8(mask >> 8), UInt8(mask & 0xff)])
        case nil:
            throw FanHardwareError.modeKeyMissing
        }
    }

    private static func forceMask(from value: FanitoSMCValue) -> UInt16 {
        let raw = bytes(of: value)
        guard raw.count >= 2 else { return UInt16(raw.first ?? 0) }
        return UInt16(raw[0]) << 8 | UInt16(raw[1])
    }

    /// SMC 说所有候选键都不存在时返回 nil；其他失败原样抛出，
    /// 因为它们说明不了键存不存在。
    private static func detectModeControl(in store: SMCKeyStore) throws -> ModeControl? {
        var unanswered: Error?
        func exists(_ key: String) -> Bool {
            do {
                _ = try store.read(key)
                return true
            } catch {
                if (error as? FanHardwareError)?.isKeyNotFound != true, unanswered == nil { unanswered = error }
                return false
            }
        }
        for format in perFanFormats where exists(String(format: format, 0)) {
            return .perFan(format)
        }
        if exists(forceMaskKey) {
            return .forceMask
        }
        if let unanswered {
            log.error("Fan mode key probe failed; will probe again: \(unanswered.localizedDescription, privacy: .public)")
            throw unanswered
        }
        log.error("No fan mode key (F0md/F0Md/FS!) found in SMC")
        return nil
    }

    private static func bytes(of value: FanitoSMCValue) -> [UInt8] {
        withUnsafeBytes(of: value.bytes) {
            Array($0.prefix(Int(min(value.data_size, 32))))
        }
    }

    /// 读 `flt `（4 字节，原生字节序）或 `fpe2`（2 字节定点，2 位小数）。
    private func readFloat(_ name: String) throws -> Float {
        let value = try store.read(name)
        let raw = Self.bytes(of: value)
        if value.data_size == 4, raw.count >= 4 {
            return raw.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        }
        if value.data_size == 2, raw.count >= 2 {
            return Float(UInt16(raw[0]) << 8 | UInt16(raw[1])) / 4
        }
        throw FanHardwareError.invalidValue(name)
    }

    private func writeFloat(_ name: String, value: Float) throws {
        // 读到的 Mn / Mx 是垃圾值时不能进 UInt16(_:)，NaN 或溢出会直接崩。
        guard value.isFinite, (0...16_383).contains(value) else { throw FanHardwareError.invalidValue(name) }
        let metadata = try store.read(name)
        let encoded: [UInt8]
        if metadata.data_size == 4 {
            encoded = withUnsafeBytes(of: value) { Array($0) }
        } else if metadata.data_size == 2 {
            let raw = UInt16(max(0, value) * 4)
            encoded = [UInt8(raw >> 8), UInt8(raw & 0xff)]
        } else {
            throw FanHardwareError.invalidValue(name)
        }
        try write(name, metadata: metadata, bytes: encoded)
    }

    private func writeBytes(_ name: String, bytes: [UInt8]) throws {
        let metadata = try store.read(name)
        try write(name, metadata: metadata, bytes: bytes)
    }

    private func write(
        _ name: String,
        metadata: FanitoSMCValue,
        bytes: [UInt8]
    ) throws {
        var value = metadata
        withUnsafeMutableBytes(of: &value.bytes) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.prefix(Int(value.data_size)).enumerated() {
                buffer[index] = byte
            }
        }
        try store.write(name, value)
    }
}
