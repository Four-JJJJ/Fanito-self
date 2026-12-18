import Foundation
import Synchronization
import libkern.OSThermalNotification
import notify

struct FanObservation: Equatable, Sendable {
    let mode: Int?
    let target: Float?
    let actual: Float?
}

private final class PressureSource: Sendable {
    private let token = Mutex<Int32>(NOTIFY_TOKEN_INVALID)

    func read() -> Int? {
        token.withLock { handle in
            if handle == NOTIFY_TOKEN_INVALID,
               notify_register_check(kOSThermalNotificationPressureLevelName, &handle) != NOTIFY_STATUS_OK {
                handle = NOTIFY_TOKEN_INVALID
                return nil
            }
            var level: UInt64 = 0
            guard notify_get_state(handle, &level) == NOTIFY_STATUS_OK else {
                notify_cancel(handle)
                handle = NOTIFY_TOKEN_INVALID
                return nil
            }
            return Int(exactly: level)
        }
    }

    deinit {
        token.withLock { if $0 != NOTIFY_TOKEN_INVALID { notify_cancel($0) } }
    }
}

final class FanProtection: Sendable {
    struct Fault: Sendable {
        let code: String
        let detectedAt: TimeInterval
        var pressure: Int?
        var hotspot: Double?
        var fan: Int?
        var commandedAt: TimeInterval?
        var target: Float?
        var observation: FanObservation?
    }

    struct Fan: Sendable {
        enum Health: String, Sendable {
            case unlocked, stopped, transition, tracking, dataLost, targetRejected, deviation, stalled
        }

        var commandedAt: TimeInterval
        var target: Float
        var checkingFrom: TimeInterval
        var observation: FanObservation?
        var state = Health.transition
        private var suspect: Health?
        private var suspectSince: TimeInterval?

        init(target: Float, now: TimeInterval, grace: TimeInterval) {
            self.commandedAt = now
            self.target = target
            self.checkingFrom = now + grace
        }

        private func classify(_ reading: FanObservation, now: TimeInterval) -> Health {
            guard let mode = reading.mode else { return .dataLost }
            guard mode == 1 else { return .unlocked }
            guard let accepted = reading.target else { return .dataLost }
            guard abs(accepted - target) <= FanHardwareDriver.targetTolerance else { return .targetRejected }
            guard let actual = reading.actual else { return .dataLost }
            guard target > 0 else { return actual == 0 ? .stopped : .transition }
            guard now >= checkingFrom else { return .transition }
            if actual == 0 { return .stalled }
            if abs(actual - target) > max(300, target * 0.25) { return .deviation }
            return .tracking
        }

        mutating func observe(_ reading: FanObservation, now: TimeInterval) -> Bool {
            observation = reading
            let next = classify(reading, now: now)
            switch next {
            case .transition, .tracking, .stopped:
                suspect = nil
                suspectSince = nil
                state = next
                return false
            case .dataLost, .unlocked, .targetRejected, .deviation, .stalled:
                if suspect != next {
                    suspect = next
                    suspectSince = now
                }
                let sustained = now - (suspectSince ?? now) >= FanProtection.failureInterval
                state = !sustained && (next == .stalled || next == .deviation) ? .transition : next
                return sustained
            }
        }
    }

    private struct State {
        var moderateSince: TimeInterval?
        var missingPressureSince: TimeInterval?
        var missingHotspotSince: TimeInterval?
        var fans: [Int: Fan] = [:]
        var lastFault: Fault?

        mutating func trip(_ fault: Fault) -> String {
            lastFault = fault
            DecisionLog.shared.record(DecisionEvent(phase: .releasing, fault: fault.code), at: fault.detectedAt)
            return fault.code
        }
    }

    private static let failureInterval: TimeInterval = 10
    private let pressure: @Sendable () -> Int?
    private let hotspotKeys: [String]
    private let hotspotLimit: Double
    private let startupGrace: TimeInterval
    private let profile: SensorTables.Profile?
    private let state = Mutex(State())

    var lastFault: Fault? { state.withLock { $0.lastFault } }
    var fans: [Int: Fan] { state.withLock { $0.fans } }

    static func live() -> FanProtection {
        let table = SensorTables.current
        let profile = table.localProfile
        let source = PressureSource()
        return FanProtection(
            pressure: { source.read() },
            hotspotKeys: profile?.hotspotKeys ?? [],
            hotspotLimit: profile?.hotspotLimit ?? .infinity,
            startupGrace: profile?.startupGrace ?? table.startupGrace,
            profile: profile
        )
    }

    init(pressure: @escaping @Sendable () -> Int? = { 0 }, hotspotKeys: [String] = [],
         hotspotLimit: Double = 100, startupGrace: TimeInterval = 15, profile: SensorTables.Profile? = nil) {
        self.pressure = pressure
        self.hotspotKeys = hotspotKeys
        self.hotspotLimit = hotspotLimit
        self.startupGrace = startupGrace
        self.profile = profile
    }

    // 解锁可能耗时很久，压力检查不能等硬件队列。
    func checkPressure(now: TimeInterval, acquiring: Bool = false) -> String? {
        let level = pressure()
        return state.withLock { state in
            guard let level, level >= 0 else {
                state.moderateSince = nil
                let since = state.missingPressureSince ?? now
                state.missingPressureSince = since
                guard acquiring || now - since >= Self.failureInterval else { return nil }
                return state.trip(Fault(code: "pressureUnavailable", detectedAt: now))
            }
            state.missingPressureSince = nil
            if level >= 2 {
                return state.trip(Fault(code: "heavyPressure", detectedAt: now, pressure: level))
            }
            guard level == 1 else {
                state.moderateSince = nil
                return nil
            }
            let since = state.moderateSince ?? now
            state.moderateSince = since
            guard now - since >= 60 else { return nil }
            return state.trip(Fault(code: "sustainedPressure", detectedAt: now, pressure: level))
        }
    }

    func confirmed(targets: [Int: Float], now: TimeInterval) {
        state.withLock { state in
            for (index, target) in targets {
                // 只有首次接管和从停转起步才给启动宽限，曲线连续调速不能掩盖停转。
                if var fan = state.fans[index], fan.target > 0, target > 0 {
                    fan.commandedAt = now
                    fan.target = target
                    state.fans[index] = fan
                } else {
                    state.fans[index] = Fan(target: target, now: now, grace: startupGrace)
                }
            }
        }
    }

    func checkHotspot(driver: FanHardwareDriver, now: TimeInterval, acquiring: Bool = false) -> String? {
        // SMC 调用放在锁外，硬件阻塞时仍能撤销租约。
        let temperatures = hotspotKeys.compactMap { key in
            driver.protectionValue(key).flatMap(temperature)
        }
        return state.withLock { state in
            if let hotspot = temperatures.max(), hotspot >= hotspotLimit {
                return state.trip(Fault(code: "hotspot", detectedAt: now, hotspot: hotspot))
            }
            // 表中只列夹具证实可读的热点。某一枚失联时，其他低温读数不能替它担保。
            if temperatures.count == hotspotKeys.count {
                state.missingHotspotSince = nil
            } else {
                let since = state.missingHotspotSince ?? now
                state.missingHotspotSince = since
                if acquiring || now - since >= Self.failureInterval {
                    return state.trip(Fault(code: "hotspotUnavailable", detectedAt: now))
                }
            }
            return nil
        }
    }

    func checkHardware(driver: FanHardwareDriver, now: TimeInterval, acquiring: Bool = false) -> String? {
        if let fault = checkHotspot(driver: driver, now: now, acquiring: acquiring) { return fault }

        let indexes = fans.keys.sorted()
        guard !indexes.isEmpty else { return nil }
        let samples = Dictionary(uniqueKeysWithValues: indexes.map { ($0, driver.protectionReading(fan: $0)) })
        DecisionLog.shared.record(DecisionEvent(
            phase: .controlled, actualRPMs: samples.compactMapValues { $0.actual.map(Double.init) },
            targets: samples.compactMapValues(\.target), modes: samples.compactMapValues(\.mode)
        ), at: now)
        return state.withLock { state in
            for index in indexes {
                guard let sample = samples[index], state.fans[index]?.observe(sample, now: now) == true,
                      let fan = state.fans[index] else { continue }
                let code = "fan\(index).\(fan.state.rawValue)"
                return state.trip(Fault(code: code, detectedAt: now, fan: index,
                                        commandedAt: fan.commandedAt, target: fan.target, observation: sample))
            }
            return nil
        }
    }

    private func temperature(_ value: FanitoSMCValue) -> Double? {
        let type = withUnsafeBytes(of: value.data_type.bigEndian) { String(decoding: $0, as: UTF8.self) }
        guard SensorTables.normalizedType(type) == "flt", value.data_size == 4,
              profile?.acceptsTemperature(type: type, length: 4) != false else { return nil }
        let celsius = withUnsafeBytes(of: value.bytes) { Double($0.loadUnaligned(as: Float.self)) }
        return (10...120).contains(celsius) ? celsius : nil
    }

    func reset() {
        state.withLock { $0 = State(lastFault: $0.lastFault) }
    }
}
