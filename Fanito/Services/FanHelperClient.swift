import Foundation
import os
import Synchronization

/// 后台服务调用失败。
nonisolated struct HelperClientError: LocalizedError, Sendable {
    /// 服务给出的英文原因，或 App 自己的失败说明。
    let message: String
    /// 连接类失败要引导去系统设置，硬件错误不用。
    let isConnectionFailure: Bool
    /// 回复一直没到，而不是连接被拒绝。
    let isTimeout: Bool
    /// 服务返回的结构化原因；App 自己产生的失败为 nil。
    let failure: HelperControlFailure?
    /// 连接类失败的系统错误（域和码）。
    let underlying: NSError?
    let receipt: ControlReceipt?

    init(message reply: String, isConnectionFailure: Bool = false, isTimeout: Bool = false, underlying: NSError? = nil) {
        let failure = HelperControlFailure.decode(reply: reply)
        self.message = failure?.message ?? reply
        self.failure = failure
        self.isConnectionFailure = isConnectionFailure
        self.isTimeout = isTimeout
        self.underlying = underlying
        self.receipt = nil
    }

    init(receipt: ControlReceipt) {
        self.receipt = receipt
        failure = receipt.failure
        message = receipt.failure?.message ?? receipt.rejection?.rawValue ?? "Fan control failed"
        isConnectionFailure = receipt.rejection == .incompatible
        isTimeout = false
        underlying = nil
    }

    var errorDescription: String? { userMessage }

    /// 持续被 SMC 拒绝（模式键写入返回 kSMCBadCommand 0x82，或解锁一直不成功）。
    /// 睡眠和 DarkWake 之后这种拒绝可能持续几分钟，偶尔要重启 Mac 才好。
    var indicatesSMCWriteLockout: Bool {
        guard let failure else { return false }
        if failure.code == .unlockTimeout { return true }
        guard failure.code == .smcOperationFailed, failure.resultCode == Self.badCommandResult,
              failure.operation == "write", failure.stage == "mode", let key = failure.smcKey else { return false }
        return key == "FS! " || key.range(of: "^F[0-7](Md|md)$", options: .regularExpression) != nil
    }

    /// 0x10000 | kSMCBadCommand，桥接层返回 SMC 结果字节的形式。
    static let badCommandResult: Int32 = 0x1_0082

    /// 是服务因为 Mac 正在睡眠而拒绝的。
    var isSystemSleeping: Bool { failure?.code == .systemSleeping || receipt?.rejection == .sleeping }

    /// 显示给用户的原因，带错误码。
    var userMessage: String {
        if let failure {
            return Self.text(for: failure)
        }
        if let rejection = receipt?.rejection {
            switch rejection {
            case .ownedByAnotherSession:
                return FanitoLocalization.string("Another user's Fanito is controlling the fans.")
            case .protectionTriggered, .protectionUnavailable:
                return FanitoLocalization.string("Fan protection stopped control. Check the fans and temperature before choosing a mode again.")
            case .recoveryRequired:
                return FanitoLocalization.string("The fans may still be running at manual speeds.")
            case .staleSample, .leaseExpired:
                return FanitoLocalization.string("Fan control needs a fresh reading.")
            default:
                return FanitoLocalization.format("The fan control service rejected the request (%@)", rejection.rawValue)
            }
        }
        if receipt?.rollbackFailed == true {
            return FanitoLocalization.string("The fans may still be running at manual speeds.")
        }
        if isTimeout {
            return FanitoLocalization.string("The fan control service did not respond. Reinstall it in Settings, or restart Fanito. (timeout)")
        }
        if isConnectionFailure {
            if let underlying {
                return FanitoLocalization.format(
                    "Can't reach the fan control service: %@ (%@ %d)",
                    underlying.localizedDescription, underlying.domain, underlying.code
                )
            }
            return FanitoLocalization.format("Can't reach the fan control service: %@", message)
        }
        return message
    }

    private static func text(for failure: HelperControlFailure) -> String {
        func hex(_ code: Int32) -> String { "0x" + String(UInt32(bitPattern: code), radix: 16, uppercase: true) }
        switch failure.code {
        case .smcConnectionFailed:
            return FanitoLocalization.format(
                "Can't open the Mac's fan controller (%@)", failure.resultCode.map(hex) ?? failure.code.rawValue
            )
        case .smcOperationFailed:
            if failure.operation == "read" {
                return FanitoLocalization.format(
                    "The fan controller could not read %@ (%@)",
                    failure.smcKey ?? "?", failure.resultCode.map(hex) ?? failure.code.rawValue
                )
            }
            return FanitoLocalization.format(
                "The fan controller refused the write to %@ (%@)",
                failure.smcKey ?? "?", failure.resultCode.map(hex) ?? failure.code.rawValue
            )
        case .smcInvalidValue:
            return FanitoLocalization.format(
                "The fan controller returned unexpected data for %@ (%@)",
                failure.smcKey ?? "?", failure.code.rawValue
            )
        case .unlockTimeout:
            return FanitoLocalization.format(
                "Fan %d did not unlock for manual control in time (%@)",
                (failure.fanIndex ?? 0) + 1, failure.code.rawValue
            )
        case .modeKeyMissing:
            return FanitoLocalization.format(
                "This Mac doesn't expose manual fan control (%@)", failure.code.rawValue
            )
        case .invalidRequest:
            return FanitoLocalization.format("The fan request was invalid (%@)", failure.code.rawValue)
        case .systemSleeping:
            return FanitoLocalization.format(
                "The Mac is going to sleep, so macOS has the fans (%@)", failure.code.rawValue
            )
        case .handBackRefused:
            guard let fan = failure.fanIndex else {
                return FanitoLocalization.format(
                    "The fan controller didn't let macOS take the fans back (%@)", failure.smcKey ?? failure.code.rawValue
                )
            }
            return FanitoLocalization.format(
                "Fan %d stayed in manual mode after being handed back to macOS (%@)", fan + 1, failure.code.rawValue
            )
        }
    }
}

/// 超时、断连和回复只能有一个完成调用方。
nonisolated final class ReplyGate: Sendable {
    private struct State {
        var replied = false
        var timeout: DispatchWorkItem?
    }
    private let state = Mutex(State())

    func once(_ action: () -> Void) {
        let won = state.withLock {
            guard !$0.replied else { return false }
            $0.replied = true
            $0.timeout?.cancel()
            $0.timeout = nil
            return true
        }
        if won { action() }
    }

    func scheduleTimeout(after interval: TimeInterval, _ action: @escaping @Sendable () -> Void) {
        state.withLock {
            guard !$0.replied else { return }
            $0.timeout?.cancel()
            let work = DispatchWorkItem { [self] in once(action) }
            $0.timeout = work
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + interval, execute: work)
        }
    }
}

nonisolated protocol FanHelperControlling: AnyObject, Sendable {
    var onConnectionReset: (@Sendable () -> Void)? { get set }
    var connectionGeneration: UInt64 { get }
    func setExpectedFanCount(_ count: Int)
    func runningBuild() async throws -> String
    func restoreBeforeMigration() async throws
    func verifySession() async throws -> ControlReceipt
    func apply(_ targets: [Int: Float], sample: SampleStamp, explicit: Bool) async throws -> ControlReceipt
    func renew(sample: SampleStamp) async throws -> ControlReceipt
    func status() async throws -> ControlReceipt
    func restoreAutomatic() async throws
    func restoreAutomaticBlocking(timeout: TimeInterval) -> Bool
}

nonisolated final class FanHelperClient: FanHelperControlling {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "xpc")
    private enum Operation: Sendable {
        case build, legacyRelease, hello, acquire, apply, renew, status, release
    }

    private struct Session {
        enum Ownership { case released, active, releasing, unconfirmed }

        let lease: UUID
        let generation: UInt64
        var sequence: UInt64 = 0
        var ownership = Ownership.released
        var latestWrite: UInt64 = 0
    }

    private struct State {
        var connection: NSXPCConnection?
        var probing = false
        var generation: UInt64 = 1
        var build: String?
        var session: Session?
        var expectedFanCount = FanControlTiming.maximumFanCount
        var reset: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    private let requestTimeout: TimeInterval
    private let makeConnection: @Sendable (Bool) throws -> NSXPCConnection

    var onConnectionReset: (@Sendable () -> Void)? {
        get { state.withLock { $0.reset } }
        set { state.withLock { $0.reset = newValue } }
    }

    var connectionGeneration: UInt64 { state.withLock { $0.generation } }

    init(requestTimeout: TimeInterval = 3) {
        self.requestTimeout = max(requestTimeout, 0.01)
        let team = OwnCodeSignature.teamIdentifier()
        makeConnection = { probing in
            let requirement = probing ? FanitoService.helperRequirement(teamID: team)
                : FanitoService.controlRequirement(teamID: team)
            guard let requirement else { throw Self.connectFailure() }
            let connection = NSXPCConnection(machServiceName: FanitoService.helperBundleID, options: .privileged)
            connection.setCodeSigningRequirement(requirement)
            return connection
        }
    }

    #if DEBUG
    /// 仅供匿名监听器测试，不接入系统服务。
    init(requestTimeout: TimeInterval, makeConnection: @escaping @Sendable () -> NSXPCConnection) {
        self.requestTimeout = max(requestTimeout, 0.01)
        self.makeConnection = { _ in makeConnection() }
    }
    #endif

    deinit {
        state.withLock { $0.connection?.invalidate() }
    }

    func setExpectedFanCount(_ count: Int) {
        if count > 0 { state.withLock { $0.expectedFanCount = count } }
    }

    func runningBuild() async throws -> String {
        try await call(.build).build
    }

    func restoreBeforeMigration() async throws {
        let generation = connectionGeneration
        do {
            _ = try await call(.legacyRelease, generation: generation)
        } catch let error as HelperClientError where error.failure?.code == .invalidRequest {
            // 新版服务拒绝旧选择子。必须按会话交还，不能绕过另一位持有者。
            _ = try await call(.hello, generation: generation)
            _ = try await call(.release, generation: generation)
        }
        clearConnection(generation: generation, notify: false)
    }

    func verifySession() async throws -> ControlReceipt {
        try await call(.hello)
    }

    func apply(_ targets: [Int: Float], sample: SampleStamp, explicit: Bool) async throws -> ControlReceipt {
        try await call(.apply, targets: targets, sample: sample, explicit: explicit)
    }

    func renew(sample: SampleStamp) async throws -> ControlReceipt {
        try await call(.renew, sample: sample)
    }

    func status() async throws -> ControlReceipt {
        try await call(.status)
    }

    func restoreAutomatic() async throws {
        _ = try await call(.release)
    }

    func restoreAutomaticBlocking(timeout: TimeInterval) -> Bool {
        let signal = DispatchSemaphore(value: 0)
        let outcome = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let generation = connectionGeneration
        let gate = ReplyGate()
        send(.release, generation: generation, timeout: timeout, gate: gate) { result in
            outcome.withLock {
                if $0 == nil { $0 = (try? result.get().phase) == .released }
            }
            signal.signal()
        }
        if signal.wait(timeout: .now() + timeout) == .timedOut {
            // 回调可能已赢得单次完成权，但尚未记录结果，不能再让它改写超时结论。
            outcome.withLock { $0 = false }
            gate.once {}
            clearConnection(generation: generation)
            return false
        }
        return outcome.withLock { $0 == true }
    }

    private func call(
        _ operation: Operation, generation: UInt64? = nil,
        targets: [Int: Float] = [:], sample: SampleStamp? = nil, explicit: Bool = false
    ) async throws -> ControlReceipt {
        try await withCheckedThrowingContinuation { continuation in
            send(operation, generation: generation ?? connectionGeneration, targets: targets,
                 sample: sample, explicit: explicit, gate: ReplyGate()) { result in
                continuation.resume(with: result)
            }
        }
    }

    private static func connectFailure() -> HelperClientError {
        HelperClientError(message: "Unable to connect to the fan control service", isConnectionFailure: true)
    }

    /// 序号分配与异步发包在同一把锁内，等待解锁回复时仍可发续租、交还。
    private func send(
        _ operation: Operation, generation: UInt64,
        targets: [Int: Float] = [:], sample: SampleStamp? = nil, explicit: Bool = false,
        timeout: TimeInterval? = nil, gate: ReplyGate,
        completion: @escaping @Sendable (Result<ControlReceipt, Error>) -> Void
    ) {
        do {
            try state.withLock { state in
                guard state.generation == generation else { throw Self.connectFailure() }
                let verb = operation == .apply && state.session?.ownership != .active ? Operation.acquire : operation
                let request = try Self.prepare(verb, state: &state, targets: targets, sample: sample, explicit: explicit)
                // 旧签名只能用于探测和交还。握手必须换用仅允许当前服务标识的连接。
                if state.probing && verb == .hello {
                    state.connection?.invalidate()
                    state.connection = nil
                }
                if state.connection == nil {
                    state.probing = verb == .build
                    let connection = try makeConnection(state.probing)
                    let identity = ObjectIdentifier(connection)
                    connection.remoteObjectInterface = NSXPCInterface(with: FanitoHelperProtocol.self)
                    connection.invalidationHandler = { [weak self] in
                        self?.clearConnection(generation: generation, identity: identity, invalidate: false)
                    }
                    connection.interruptionHandler = { [weak self] in
                        self?.clearConnection(generation: generation, identity: identity)
                    }
                    state.connection = connection
                    connection.resume()
                }
                guard let proxy = state.connection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
                    gate.once {
                        self?.clearConnection(generation: generation)
                        completion(.failure(HelperClientError(
                            message: error.localizedDescription, isConnectionFailure: true, underlying: error as NSError
                        )))
                    }
                }) as? FanitoHelperProtocol else { throw Self.connectFailure() }

                let limit = timeout ?? replyTimeout(for: verb, fanCount: state.expectedFanCount)
                gate.scheduleTimeout(after: limit) { [weak self] in
                    Self.log.error("XPC timeout: generation=\(generation) request=\(request.requestID)")
                    self?.clearConnection(generation: generation)
                    DecisionLog.shared.record(DecisionEvent(phase: .unknown, requestID: request.requestID))
                    completion(.failure(HelperClientError(
                        message: "The fan control service did not respond", isConnectionFailure: true, isTimeout: true
                    )))
                }
                let finish: @Sendable (ControlReceipt?) -> Void = { [self] receipt in
                    gate.once {
                        do {
                            guard let receipt else { throw Self.connectFailure() }
                            try accept(receipt, for: request, verb: verb, generation: generation)
                            completion(.success(receipt))
                        } catch {
                            if (error as? HelperClientError)?.isConnectionFailure == true {
                                clearConnection(generation: generation)
                            }
                            completion(.failure(error))
                        }
                    }
                }
                let reply: @Sendable (Data) -> Void = { data in
                    finish(try? JSONDecoder().decode(ControlReceipt.self, from: data))
                }
                let data = try JSONEncoder().encode(request)
                switch verb {
                case .hello: proxy.hello(data, reply: reply)
                case .acquire: proxy.acquire(data, reply: reply)
                case .apply: proxy.apply(data, reply: reply)
                case .renew: proxy.renew(data, reply: reply)
                case .release: proxy.release(data, reply: reply)
                case .status: proxy.status(data, reply: reply)
                case .build:
                    proxy.getBuildVersion { build in
                        finish(ControlReceipt(requestID: request.requestID, build: HelperLaunchBuild.sanitized(build)))
                    }
                case .legacyRelease:
                    proxy.restoreAutomatic { success, reason in
                        if success {
                            finish(ControlReceipt(requestID: request.requestID))
                        } else {
                            gate.once { completion(.failure(HelperClientError(message: reason ?? "Fan control failed"))) }
                        }
                    }
                }
            }
        } catch {
            gate.once { completion(.failure(error)) }
        }
    }

    private func replyTimeout(for operation: Operation, fanCount: Int) -> TimeInterval {
        switch operation {
        case .acquire, .apply:
            return FanControlTiming.writeReplyTimeout(fanCount: fanCount, base: requestTimeout)
        case .release, .legacyRelease:
            return FanControlTiming.handBackWorstCase + requestTimeout
        default:
            return requestTimeout
        }
    }

    private static func prepare(
        _ verb: Operation, state: inout State, targets: [Int: Float], sample: SampleStamp?, explicit: Bool
    ) throws -> ControlRequest {
        switch verb {
        case .hello, .build: return ControlRequest()
        case .legacyRelease:
            guard let build = state.build, build != "unknown" else { throw connectFailure() }
            return ControlRequest()
        default: break
        }
        guard var session = state.session,
              session.ownership == .active || session.ownership == .released || verb == .release || verb == .status,
              verb != .renew || session.ownership == .active else { throw connectFailure() }
        session.sequence += 1
        if verb == .acquire || verb == .apply || verb == .release {
            session.latestWrite = session.sequence
            session.ownership = verb == .release ? .releasing : .active
        }
        state.session = session
        return ControlRequest(
            lease: session.lease, generation: session.generation, sequence: session.sequence,
            sample: sample, targets: targets, explicit: explicit
        )
    }

    private func accept(
        _ receipt: ControlReceipt, for request: ControlRequest, verb: Operation, generation: UInt64
    ) throws {
        guard request.version == receipt.version, request.requestID == receipt.requestID else {
            throw Self.connectFailure()
        }
        if verb != .build && verb != .legacyRelease { DecisionLog.shared.record(receipt) }
        let failed = !receipt.succeeded
        try state.withLock { state in
            guard generation == state.generation else { throw Self.connectFailure() }
            switch verb {
            case .build: state.build = receipt.build
            case .legacyRelease: break
            case .hello:
                guard !failed else { throw HelperClientError(receipt: receipt) }
                guard let lease = receipt.lease, receipt.generation > 0,
                      !receipt.build.isEmpty, receipt.build != "unknown",
                      state.build == nil || state.build == receipt.build else { throw Self.connectFailure() }
                if let existing = state.session {
                    guard existing.lease == lease, existing.generation == receipt.generation else {
                        throw Self.connectFailure()
                    }
                } else {
                    state.session = Session(lease: lease, generation: receipt.generation)
                }
            default:
                guard receipt.lease == request.lease, receipt.generation == request.generation else {
                    throw Self.connectFailure()
                }
                if var session = state.session, request.sequence >= session.latestWrite {
                    if verb == .release {
                        // 另一会话持有能证明本方已无控制权，但仍须把拒绝传回控制器。
                        let foreignOwner = receipt.rejection == .ownedByAnotherSession
                            && receipt.failure == nil && !receipt.rollbackFailed
                        let released = receipt.succeeded && receipt.phase == .released
                        session.ownership = released || foreignOwner ? .released : .unconfirmed
                    } else if session.ownership != .releasing {
                        // 睡眠时服务会独立交还。状态查询不能越过仍在途的交还。
                        if receipt.phase == .recoveryRequired || receipt.rollbackFailed {
                            session.ownership = .unconfirmed
                        } else if (receipt.phase == .released && (!failed || receipt.rejection == .protectionTriggered))
                                    || ((verb == .apply || verb == .acquire) && failed) {
                            session.ownership = .released
                        }
                    }
                    state.session = session
                }
            }
            if failed || (verb == .release && receipt.phase != .released) {
                throw HelperClientError(receipt: receipt)
            }
        }
    }

    private func clearConnection(generation: UInt64, identity: ObjectIdentifier? = nil,
                                 notify: Bool = true, invalidate: Bool = true) {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            guard state.generation == generation, let connection = state.connection,
                  identity == nil || identity == ObjectIdentifier(connection) else { return nil }
            state.connection = nil
            state.generation += 1
            state.session = nil
            state.build = nil
            if invalidate { connection.invalidate() }
            return notify ? state.reset : nil
        }
        handler?()
    }
}
