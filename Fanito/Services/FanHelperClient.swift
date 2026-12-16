import Foundation
import os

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

    init(message reply: String, isConnectionFailure: Bool = false, isTimeout: Bool = false, underlying: NSError? = nil) {
        let failure = HelperControlFailure.decode(reply: reply)
        self.message = failure?.message ?? reply
        self.failure = failure
        self.isConnectionFailure = isConnectionFailure
        self.isTimeout = isTimeout
        self.underlying = underlying
    }

    var errorDescription: String? { userMessage }

    /// 持续被 SMC 拒绝（模式键写入返回 kSMCBadCommand 0x82，或解锁一直不成功）。
    /// 睡眠和 DarkWake 之后这种拒绝可能持续几分钟，偶尔要重启 Mac 才好。
    var indicatesSMCWriteLockout: Bool {
        guard let failure else { return false }
        return failure.code == .unlockTimeout || failure.resultCode == Self.badCommandResult
    }

    /// 0x10000 | kSMCBadCommand，桥接层返回 SMC 结果字节的形式。
    static let badCommandResult: Int32 = 0x1_0082

    /// 是服务因为 Mac 正在睡眠而拒绝的。
    var isSystemSleeping: Bool { failure?.code == .systemSleeping }

    /// 显示给用户的原因，带错误码。
    var userMessage: String {
        if let failure {
            return Self.text(for: failure)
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

/// 把一次 XPC 回复和它的超时串行化。守护进程可能接受连接却不调用回复块，
/// 所以光防重复回复不够：每个 continuation 还必须有一条有限时间的出路。
nonisolated final class ReplyGate: @unchecked Sendable {
    private var replied = false
    private var timeoutWorkItem: DispatchWorkItem?
    private let lock = NSLock()

    func once(_ action: () -> Void) {
        lock.lock()
        guard !replied else {
            lock.unlock()
            return
        }
        replied = true
        let pendingTimeout = timeoutWorkItem
        timeoutWorkItem = nil
        lock.unlock()
        pendingTimeout?.cancel()
        action()
    }

    func scheduleTimeout(
        after interval: TimeInterval,
        _ action: @escaping @Sendable () -> Void
    ) {
        let workItem = DispatchWorkItem { [self] in
            once(action)
        }
        lock.lock()
        guard !replied else {
            lock.unlock()
            return
        }
        timeoutWorkItem?.cancel()
        timeoutWorkItem = workItem
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + interval,
            execute: workItem
        )
    }
}

/// 给每条缓存的 XPC 连接一个递增的代号，旧连接延迟到达的回调不会清掉它的替代者。
nonisolated struct HelperConnectionGenerations {
    private(set) var current: UInt64 = 0

    mutating func issue() -> UInt64 {
        current &+= 1
        return current
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        generation == current
    }
}

/// `FanController` 用到的服务客户端能力；单独成协议是为了不连真实服务也能测试控制流程。
nonisolated protocol FanHelperControlling: AnyObject, Sendable {
    var onConnectionReset: (@Sendable () -> Void)? { get set }
    func setExpectedFanCount(_ count: Int)
    func setFanTargets(_ targets: [Int: Float]) async throws
    func restoreAutomatic() async throws
    func runningBuild() async throws -> String
    func restoreAutomaticBlocking(timeout: TimeInterval) -> Bool
}

/// 特权后台服务的带类型客户端，断线自动重连。
nonisolated final class FanHelperClient: FanHelperControlling, @unchecked Sendable {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "xpc")
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var connectionGenerations = HelperConnectionGenerations()
    private let requestTimeout: TimeInterval
    private let makeConnection: @Sendable () -> NSXPCConnection
    /// 在拿到真实风扇数之前，按服务接受的最大数量估计超时。
    private var expectedFanCount = FanControlTiming.maximumFanCount
    /// 连接被拆掉后调用（回复超时，或服务进程中断）。
    /// 服务在最后一个客户端断开时会交还 macOS，所以持有者必须重新下发它认为仍在生效的模式。
    var onConnectionReset: (@Sendable () -> Void)?

    init(
        requestTimeout: TimeInterval = 3,
        makeConnection: @escaping @Sendable () -> NSXPCConnection = {
            NSXPCConnection(machServiceName: FanitoService.helperBundleID, options: .privileged)
        }
    ) {
        self.requestTimeout = max(requestTimeout, 0.01)
        self.makeConnection = makeConnection
    }

    func setExpectedFanCount(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        expectedFanCount = count
        lock.unlock()
    }

    /// 写入超时会拆掉连接，服务随之交还自动控制，所以超时必须长于驱动自己的解锁重试。
    private var writeTimeout: TimeInterval {
        lock.lock()
        let count = expectedFanCount
        lock.unlock()
        return FanControlTiming.writeReplyTimeout(fanCount: count, base: requestTimeout)
    }

    deinit {
        lock.lock()
        let current = connection
        connection = nil
        lock.unlock()
        current?.invalidate()
    }

    /// 按风扇序号下发目标转速。
    func setFanTargets(_ targets: [Int: Float]) async throws {
        let indexes = targets.keys.sorted()
        let rpms = indexes.map { targets[$0] ?? 0 }
        try await callVoid { proxy, reply in proxy.setFanTargets(indexes, rpms: rpms, reply: reply) }
    }

    func restoreAutomatic() async throws {
        try await callVoid { proxy, reply in proxy.restoreAutomatic(reply: reply) }
    }

    /// 服务进程启动时所属 App 的构建号。
    func runningBuild() async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let gate = ReplyGate()
            let (connection, generation) = activeConnection()
            scheduleTimeout(for: gate, generation: generation, continuation: continuation)
            guard let proxy = proxy(using: connection, error: { error in
                gate.once { continuation.resume(throwing: error) }
            }) else {
                gate.once { continuation.resume(throwing: Self.connectFailure()) }
                return
            }
            proxy.getBuildVersion { build in
                gate.once { continuation.resume(returning: build) }
            }
        }
    }

    /// 退出时同步交还，阻塞当前线程直到回复或超时。返回是否确认已交还。
    func restoreAutomaticBlocking(timeout: TimeInterval) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        let result = ResultBox()
        let gate = ReplyGate()
        let connection = activeConnection().connection
        guard let proxy = proxy(using: connection, error: { _ in gate.once { semaphore.signal() } }) else { return false }
        proxy.restoreAutomatic { success, _ in
            gate.once {
                result.value = success
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + timeout)
        return result.value
    }

    private final class ResultBox: @unchecked Sendable {
        var value = false
    }

    private static func connectFailure() -> HelperClientError {
        HelperClientError(message: "Unable to connect to the fan control service", isConnectionFailure: true)
    }

    private func callVoid(
        _ body: @escaping (
            FanitoHelperProtocol,
            @escaping @Sendable (Bool, String?) -> Void
        ) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = ReplyGate()
            let (connection, generation) = activeConnection()
            scheduleTimeout(for: gate, generation: generation, continuation: continuation, after: writeTimeout)
            guard let proxy = proxy(using: connection, error: { error in
                gate.once { continuation.resume(throwing: error) }
            }) else {
                gate.once { continuation.resume(throwing: Self.connectFailure()) }
                return
            }
            body(proxy) { success, error in
                gate.once {
                    if success {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: HelperClientError(message: error ?? "Fan control failed"))
                    }
                }
            }
        }
    }

    private func scheduleTimeout<Value>(
        for gate: ReplyGate,
        generation: UInt64,
        continuation: CheckedContinuation<Value, Error>,
        after timeout: TimeInterval? = nil
    ) {
        let limit = timeout ?? requestTimeout
        gate.scheduleTimeout(after: limit) { [weak self] in
            Self.log.error("XPC request timed out: seconds=\(limit) generation=\(generation)")
            // 只拆掉发起请求的连接，旧请求超时不能中断已经恢复的新连接。
            self?.clearConnection(generation: generation, notify: true, invalidate: true)
            continuation.resume(
                throwing: HelperClientError(
                    message: "The fan control service did not respond",
                    isConnectionFailure: true,
                    isTimeout: true
                )
            )
        }
    }

    private func proxy(
        using connection: NSXPCConnection,
        error handler: @escaping @Sendable (Error) -> Void
    ) -> FanitoHelperProtocol? {
        return connection.remoteObjectProxyWithErrorHandler { error in
            let nsError = error as NSError
            Self.log.error("XPC proxy error: domain=\(nsError.domain, privacy: .public) code=\(nsError.code) message=\(nsError.localizedDescription, privacy: .public)")
            handler(HelperClientError(
                message: error.localizedDescription,
                isConnectionFailure: true,
                underlying: error as NSError
            ))
        } as? FanitoHelperProtocol
    }

    private func activeConnection() -> (connection: NSXPCConnection, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if let connection {
            return (connection, connectionGenerations.current)
        }
        let newConnection = makeConnection()
        let generation = connectionGenerations.issue()
        newConnection.remoteObjectInterface = NSXPCInterface(with: FanitoHelperProtocol.self)
        newConnection.invalidationHandler = { [weak self] in
            Self.log.notice("XPC connection invalidated: generation=\(generation)")
            self?.clearConnection(generation: generation, notify: false)
        }
        newConnection.interruptionHandler = { [weak self] in
            Self.log.error("XPC connection interrupted: generation=\(generation)")
            // 服务进程退出或崩溃：它重启后不记得任何模式，要让持有者重新下发。
            self?.clearConnection(generation: generation, notify: true)
        }
        newConnection.resume()
        Self.log.notice("XPC connection opened: generation=\(generation)")
        connection = newConnection
        return (newConnection, generation)
    }

    private func clearConnection(generation: UInt64, notify: Bool, invalidate: Bool = false) {
        lock.lock()
        guard let current = connection, connectionGenerations.isCurrent(generation) else {
            lock.unlock()
            return
        }
        connection = nil
        lock.unlock()
        if invalidate { current.invalidate() }
        if notify { onConnectionReset?() }
    }
}
