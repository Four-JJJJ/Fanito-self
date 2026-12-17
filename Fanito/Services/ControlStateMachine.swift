import Foundation

/// 只消费观测和硬件回执。请求中的目标不能用来证明硬件执行过。
struct ControlStateMachine {
    enum Drift { case none, repair, abandon }
    enum WritePolicy {
        case hard, soft, retrying
        var failureLimit: Int {
            switch self {
            case .hard: 1
            case .soft: 5
            case .retrying: 3
            }
        }
    }

    struct RequestToken: Equatable {
        fileprivate var generation = 0
        fileprivate(set) var epoch = 0
    }

    private(set) var token = RequestToken()
    private(set) var writeInFlight = false
    private var releaseInFlight = false
    private(set) var failures = 0
    private var releaseFailures = 0
    private var policy: WritePolicy = .soft
    var forceWrite = false
    var nextAttempt: TimeInterval = 0

    var operationInFlight: Bool { writeInFlight || releaseInFlight }
    var acceptsSelection: Bool { !releaseRequired && phase != .unknown }

    func canStartOperation(releasing: Bool) -> Bool {
        // 解锁途中仅交还允许插队。交还开始后必须等到确认。
        !releaseInFlight && (releasing || (!writeInFlight && !releaseRequired))
    }

    mutating func supersede() { token.generation += 1 }

    mutating func suspend(resuming: Bool) {
        token.epoch += 1
        if !releaseRequired { transition(to: resuming ? .requested : .released) }
    }

    mutating func beginRequest(_ policy: WritePolicy) {
        supersede()
        self.policy = policy
        failures = 0
        releaseFailures = 0
        nextAttempt = 0
        forceWrite = true
    }

    mutating func beginWrite(_ sample: SampleStamp) {
        // 已在控制中、只是按曲线换目标：回执回来前风扇仍按已确认的转速在转，保持 controlled，面板不闪「尚未生效」
        let retarget = phase == .controlled && !forceWrite && policy == .soft
        writeInFlight = true
        forceWrite = false
        if !retarget { transition(to: .applying) }
        sent(sample)
    }

    mutating func endWrite() { writeInFlight = false }

    mutating func prepareRepair() {
        if policy == .soft { policy = .retrying }
    }

    mutating func shouldRetry(at now: TimeInterval) -> Bool {
        failures += 1
        guard failures < policy.failureLimit else { return false }
        nextAttempt = now + 2
        return true
    }

    mutating func beginRelease() {
        releaseInFlight = true
        transition(to: .releasing)
    }

    mutating func releaseFailed(at now: TimeInterval) {
        releaseInFlight = false
        transition(to: .recoveryRequired)
        releaseFailures += 1
        nextAttempt = now + (releaseFailures < 5 ? 5 : 60)
    }

    mutating func released(resuming: Bool) {
        releaseInFlight = false
        releaseFailures = 0
        nextAttempt = 0
        transition(to: resuming ? .requested : .released)
    }

    private(set) var phase: ControlPhase = .released
    private(set) var confirmedTargets: [Int: Int] = [:]
    private(set) var lastRequest: [Int: Int] = [:]
    private var driftCheckAt: TimeInterval?
    private(set) var driftRepairs = 0
    private var lastTemperature: SampleStamp?
    private(set) var lastFrame: SampleStamp?
    private(set) var lastLeaseSample: SampleStamp?
    private(set) var leaseDeadline: TimeInterval?
    private var acknowledgedSample: SampleStamp?

    func leaseExpired(at now: TimeInterval) -> Bool {
        guard let leaseDeadline else { return false }
        return now >= leaseDeadline
    }

    mutating func acknowledgeLease(_ sample: SampleStamp, sentAt: TimeInterval, now: TimeInterval) {
        // 以发包时刻保守计时，旧回执既不能复活已过期的租约，也不能缩短新租约。
        guard !leaseExpired(at: now), Self.isNewer(sample, than: acknowledgedSample) else { return }
        acknowledgedSample = sample
        leaseDeadline = max(leaseDeadline ?? 0, sentAt + FanControlTiming.leaseTTL)
    }

    var temperatureDeadline: TimeInterval? { lastTemperature.map { $0.capturedAt + 30 } }
    var releaseRequired: Bool { phase == .recoveryRequired || phase == .releasing }
    var engaged: Bool { phase != .released && phase != .requested }

    mutating func transition(to next: ControlPhase) {
        phase = next
        if next != .controlled {
            confirmedTargets.removeAll()
            lastRequest.removeAll()
        }
        if next != .controlled && next != .applying {
            lastLeaseSample = nil
            leaseDeadline = nil
            acknowledgedSample = nil
        }
        if next == .released || next == .requested {
            driftCheckAt = nil
            driftRepairs = 0
            resetTemperature()
        }
    }

    mutating func confirm(_ targets: [Int: Int], requested: [Int: Int], at now: TimeInterval) {
        phase = .controlled
        failures = 0
        policy = .soft
        confirmedTargets = targets
        lastRequest = requested
        // 仅接管或修复开启宽限，连续修改转速不能无限推迟检查。
        if driftCheckAt == nil { driftCheckAt = now + 5 }
    }

    mutating func drift(modes: [Bool?], at now: TimeInterval) -> Drift {
        guard let driftCheckAt, now >= driftCheckAt, !modes.isEmpty else { return .none }
        guard modes.contains(false) else {
            if modes.allSatisfy({ $0 == true }) { driftRepairs = 0 }
            return .none
        }
        driftRepairs += 1
        self.driftCheckAt = now + 5
        return driftRepairs > 3 ? .abandon : .repair
    }

    mutating func resetTemperature() { lastTemperature = nil }

    mutating func observeTemperature(_ stamp: SampleStamp) {
        if Self.isNewer(stamp, than: lastTemperature) { lastTemperature = stamp }
    }

    mutating func acceptFrame(_ stamp: SampleStamp, now: TimeInterval) -> Bool {
        guard stamp.capturedAt <= now, Self.isNewer(stamp, than: lastFrame) else { return false }
        lastFrame = stamp
        return true
    }

    mutating func sent(_ stamp: SampleStamp) {
        lastLeaseSample = stamp
    }

    func canRenew(with stamp: SampleStamp) -> Bool {
        guard let previous = lastLeaseSample else { return false }
        return stamp.capturedAt - previous.capturedAt >= FanCurveControlTarget.stepInterval - 0.1
            && Self.isNewer(stamp, than: previous)
    }

    static func isNewer(_ next: SampleStamp, than previous: SampleStamp?) -> Bool {
        guard let previous else { return true }
        return next.capturedAt >= previous.capturedAt &&
            (next.epoch > previous.epoch || (next.epoch == previous.epoch && next.sampleID > previous.sampleID))
    }
}
