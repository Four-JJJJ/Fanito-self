import Foundation
@testable import Fanito

/// 挂起一次服务调用，直到测试放行（模拟写入卡在 Ftst 解锁、服务迟迟不回话）。
nonisolated final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}

/// 假的特权服务：记下收到的写入和交还，按排好的结果回复；没排结果时一律成功。
nonisolated final class FakeHelper: FanHelperControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _onConnectionReset: (@Sendable () -> Void)?
    private var _writes: [[Int: Float]] = []
    private var _restores = 0
    private var writeOutcomes: [Error?] = []
    private var restoreOutcomes: [Error?] = []
    private var _writeGate: Gate?
    private var _buildGate: Gate?
    private var _restoreGate: Gate?
    private var _statusGate: Gate?
    private var _statusCalls = 0
    private var _buildError: Error?
    private var _reportedBuild = HelperLaunchBuild.sanitized(
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    )
    private var generation: UInt64 = 1
    private let lease = UUID()
    private var samples: [SampleStamp] = []
    private var renewSamples: [SampleStamp] = []
    private var requests: [Bool] = []
    private var renewOutcomes: [Error?] = []
    private var phase = ControlPhase.released
    var connectionGeneration: UInt64 { lock.withLock { generation } }
    var explicitRequests: [Bool] { lock.withLock { requests } }
    var writeSamples: [SampleStamp] { lock.withLock { samples } }
    var renewals: [SampleStamp] { lock.withLock { renewSamples } }

    func queueRenewals(_ outcomes: Error?...) {
        lock.withLock { renewOutcomes += outcomes }
    }

    func disconnect() {
        lock.withLock {
            generation += 1
            phase = .released
        }
        onConnectionReset?()
    }

    func verifySession() async throws -> ControlReceipt {
        let build = try await runningBuild()
        return lock.withLock {
            ControlReceipt(requestID: UUID(), build: build, lease: lease, generation: generation, phase: phase)
        }
    }

    func restoreBeforeMigration() async throws {
        try await restoreAutomatic()
        lock.withLock { generation += 1 }
    }

    var statusCalls: Int { lock.withLock { _statusCalls } }

    var statusGate: Gate? {
        get { lock.withLock { _statusGate } }
        set { lock.withLock { _statusGate = newValue } }
    }

    func status() async throws -> ControlReceipt {
        let (gate, receipt) = lock.withLock {
            _statusCalls += 1
            // 模拟服务睡前已独立交还，唤醒后的查询回复可被测试挂起。
            phase = .released
            return (_statusGate, ControlReceipt(requestID: UUID(), build: _reportedBuild, lease: lease,
                                                generation: generation, phase: phase))
        }
        if let gate { await gate.wait() }
        return receipt
    }

    func renew(sample: SampleStamp) async throws -> ControlReceipt {
        try lock.withLock {
            renewSamples.append(sample)
            if !renewOutcomes.isEmpty, let failure = renewOutcomes.removeFirst() { throw failure }
            return ControlReceipt(requestID: UUID(), build: _reportedBuild, lease: lease, generation: generation,
                                  phase: phase, targets: _writes.last ?? [:], sample: sample)
        }
    }

    var onConnectionReset: (@Sendable () -> Void)? {
        get { lock.withLock { _onConnectionReset } }
        set { lock.withLock { _onConnectionReset = newValue } }
    }

    /// 收到的每一批目标转速。
    var writes: [[Int: Float]] { lock.withLock { _writes } }
    /// 收到的交还请求数（含退出时的同步交还）。
    var restores: Int { lock.withLock { _restores } }

    /// 之后的写入在放行前一直挂着。
    var writeGate: Gate? {
        get { lock.withLock { _writeGate } }
        set { lock.withLock { _writeGate = newValue } }
    }

    /// 版本查询（确认服务可用）在放行前一直挂着。
    var buildGate: Gate? {
        get { lock.withLock { _buildGate } }
        set { lock.withLock { _buildGate = newValue } }
    }

    /// 之后的交还在放行前一直挂着（模拟服务迟迟不回）。
    var restoreGate: Gate? {
        get { lock.withLock { _restoreGate } }
        set { lock.withLock { _restoreGate = newValue } }
    }

    var buildError: Error? {
        get { lock.withLock { _buildError } }
        set { lock.withLock { _buildError = newValue } }
    }

    /// 服务自报的构建号；默认和测试宿主 App 的构建号一致。
    var reportedBuild: String {
        get { lock.withLock { _reportedBuild } }
        set { lock.withLock { _reportedBuild = newValue } }
    }

    /// 给接下来的写入排结果：nil 是成功，否则抛出这个错误。
    func queueWrites(_ outcomes: Error?...) {
        lock.withLock { writeOutcomes += outcomes }
    }

    func queueRestores(_ outcomes: Error?...) {
        lock.withLock { restoreOutcomes += outcomes }
    }

    func setExpectedFanCount(_ count: Int) {}

    func apply(_ targets: [Int: Float], sample: SampleStamp, explicit: Bool) async throws -> ControlReceipt {
        let gate = lock.withLock { () -> Gate? in
            samples.append(sample)
            requests.append(explicit)
            phase = .applying
            _writes.append(targets)
            return _writeGate
        }
        if let gate { await gate.wait() }
        let outcome = lock.withLock { () -> Error? in writeOutcomes.isEmpty ? nil : writeOutcomes.removeFirst() }
        if let outcome { throw outcome }
        return lock.withLock {
            if phase == .applying { phase = .controlled }
            return ControlReceipt(requestID: UUID(), build: _reportedBuild, lease: lease, generation: generation,
                                  phase: .controlled, targets: targets, modes: targets.mapValues { _ in 1 }, sample: sample)
        }
    }

    func restoreAutomatic() async throws {
        let (outcome, gate) = lock.withLock { () -> (Error?, Gate?) in
            _restores += 1
            phase = .releasing
            return (restoreOutcomes.isEmpty ? nil : restoreOutcomes.removeFirst(), _restoreGate)
        }
        if let gate { await gate.wait() }
        lock.withLock { phase = outcome == nil ? .released : .recoveryRequired }
        if let outcome { throw outcome }
    }

    func runningBuild() async throws -> String {
        if let gate = buildGate { await gate.wait() }
        if let error = buildError { throw error }
        return reportedBuild
    }

    func restoreAutomaticBlocking(timeout: TimeInterval) -> Bool {
        lock.withLock { _restores += 1 }
        return true
    }
}

/// 假的服务注册管理：注册状态由测试直接设置。
@MainActor
final class FakeServiceManager: FanServiceControlling {
    var status: FanServiceRegistration = .enabled
    var registrationResult: FanServiceRegistration = .enabled
    var registrationError: Error?
    var needsUpdate = false
    var onReRegister: (() -> Void)?
    private(set) var openedSettings = false
    private(set) var reRegistrations = 0
    /// 当前 App 是否在 DMG（只读卷）或 App Translocation 这类临时位置。
    var runsFromTemporaryLocation = false
    private(set) var registerCalls = 0
    private(set) var markedRegistered = 0

    func refresh() -> FanServiceRegistration { status }
    func register() throws {
        registerCalls += 1
        if let registrationError { throw registrationError }
        status = registrationResult
    }
    func openSettings() { openedSettings = true }
    func needsReRegistration(runningBuild: String?) -> Bool { needsUpdate }
    func markCurrentBundleRegistered() { markedRegistered += 1 }
    func reRegister() async throws {
        reRegistrations += 1
        try register()
        onReRegister?()
    }
}

/// 服务回复的几种失败。
nonisolated enum FakeFailure {
    static var interrupted: Error {
        HelperClientError(message: "interrupted", isConnectionFailure: true,
                          underlying: NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted))
    }

    /// 普通的 SMC 写入失败（不是锁定）。
    static var smc: Error {
        HelperClientError(message: HelperControlFailure(
            code: .smcOperationFailed, smcKey: "F0Tg", resultCode: 1, message: "test write failure"
        ).encodedReply())
    }

    static var lockout: Error {
        HelperClientError(message: HelperControlFailure(
            code: .unlockTimeout, fanIndex: 0, message: "test lockout"
        ).encodedReply())
    }

    /// 回复一直没到（超时）。
    static var timeout: Error {
        HelperClientError(message: "timeout", isConnectionFailure: true, isTimeout: true)
    }

    /// Mac 正在睡眠，服务拒绝接管。
    static var sleeping: Error {
        HelperClientError(message: HelperControlFailure(code: .systemSleeping, message: "test sleeping").encodedReply())
    }

    /// 交还后读回仍是手动。
    static var handBackRefused: Error {
        HelperClientError(message: HelperControlFailure(
            code: .handBackRefused, fanIndex: 0, message: "test hand-back refused"
        ).encodedReply())
    }
}
