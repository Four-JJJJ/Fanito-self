import Foundation
import os
import Security

final class FanitoHelperService: NSObject, NSXPCListenerDelegate, FanitoHelperProtocol,
    @unchecked Sendable {
    private static let log = Logger(subsystem: FanitoService.helperBundleID, category: "service")
    private let listener = NSXPCListener(machServiceName: FanitoService.helperBundleID)
    /// 所有 SMC 操作都在这一个串行队列上，连接重建时不会有并发调用。
    private let hardwareQueue = DispatchQueue(label: "\(FanitoService.helperBundleID).hardware")
    private let makeDriver: (UnlockAbort) throws -> FanHardwareDriver
    private var driver: FanHardwareDriver?
    /// 睡眠前、或有交还请求在排队时置位，正在进行的 Ftst 解锁轮询看到后立刻放弃，交还不用干等。
    private let unlockAbort = UnlockAbort()
    /// 实际下发过控制写入、或请求交还没成功的连接。只有这些连接断开才交还；
    /// 别的只读连接（比如另一个实例）断开不该动风扇，也不该因为它们还连着就不交还。
    private var controllingConnections: Set<ObjectIdentifier> = []
    /// 从真正的系统睡眠（`CPU` 能力位清掉）到唤醒之间为 true。
    private var isSystemSleeping = false
    private var isShuttingDown = false
    private let launchBuild: String
    // 覆盖更新后旧可执行文件可能已被移走，必须在启动时读取自己的签名。
    private let clientRequirement = FanitoHelperService.clientRequirementText(teamID: OwnCodeSignature.teamIdentifier())

    init(
        makeDriver: @escaping (UnlockAbort) throws -> FanHardwareDriver = { try FanHardwareDriver(abort: $0) },
        launchBuild: String = HelperLaunchBuild.read(
            executableURL: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        )
    ) {
        self.makeDriver = makeDriver
        self.launchBuild = HelperLaunchBuild.sanitized(launchBuild)
        super.init()
        listener.delegate = self
    }

    func run() {
        Self.log.notice("Helper started: build=\(self.launchBuild, privacy: .public) pid=\(getpid())")
        listener.resume()
        RunLoop.current.run()
    }

    /// 收到 SIGTERM / SIGINT 时先交还风扇再退出。
    func restoreForShutdown() {
        Self.log.notice("Helper received a termination signal")
        // 先打断硬件队列上正在等待的解锁。唤醒事件不能撤销退出请求。
        unlockAbort.beginHandBack()
        defer { unlockAbort.endHandBack() }
        hardwareQueue.sync {
            isShuttingDown = true
            defer { driver = nil }
            guard let driver, driver.needsAutomaticRestore else { return }
            do {
                try driver.restoreAutomatic()
            } catch {
                Self.log.error("Restore on shutdown failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 在真正的系统睡眠前（`CPU` 断电）执行，系统会等它返回。
    /// 风扇带着手动模式穿过睡眠和 DarkWake，可能让 SMC 此后拒绝所有模式写入直到重启，
    /// 所以先把风扇还给 macOS；App 在唤醒后重新下发自己的模式。
    func prepareForSleep() {
        // 先在队列外置位：队列可能正卡在一次长解锁里，要让它马上放弃
        unlockAbort.set(true)
        hardwareQueue.sync {
            isSystemSleeping = true
            // 不会为了睡觉而去打开 SMC；风扇没被接管或已交还时也不重复写。
            guard let driver, driver.needsAutomaticRestore else { return }
            Self.log.notice("System will sleep; restoring automatic fan control")
            do {
                try driver.restoreAutomatic()
            } catch {
                Self.log.error("Restore before sleep failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func systemDidWake() {
        unlockAbort.set(false)
        hardwareQueue.sync {
            isSystemSleeping = false
        }
    }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        guard let clientRequirement else {
            Self.log.error("Rejected XPC client pid \(connection.processIdentifier)")
            return false
        }
        // 每条消息仍由系统按 audit token 校验，不能只检查连接时的 PID。
        connection.setCodeSigningRequirement(clientRequirement)
        let identity = ObjectIdentifier(connection)
        connection.exportedInterface = NSXPCInterface(with: FanitoHelperProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [weak self] in
            self?.clientDidDisconnect(identity)
        }
        connection.resume()
        return true
    }

    /// 控制者断开就没人能调风扇了，交还 macOS。
    func clientDidDisconnect(_ identity: ObjectIdentifier) {
        hardwareQueue.async {
            // 取不到调用方连接时登记的是服务自己，这种情况下任何连接断开都交还，宁可多交还
            let wasController = self.controllingConnections.remove(identity) != nil
                || self.controllingConnections.contains(ObjectIdentifier(self))
            guard wasController, let driver = self.driver, driver.needsAutomaticRestore else { return }
            Self.log.notice("A controlling client disconnected; restoring automatic fan control")
            do {
                try driver.restoreAutomatic()
                self.controllingConnections.removeAll()
            } catch {
                Self.log.error("Restore after disconnect failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func setFanTargets(
        _ indexes: [Int],
        rpms: [Float],
        reply: @escaping @Sendable (Bool, String?) -> Void
    ) {
        // 校验放在最前面：即使调用方被攻破，root 接口也有边界。NaN 能穿过 min / max 钳制，必须挡掉。
        guard !indexes.isEmpty, indexes.count == rpms.count,
              indexes.count <= FanControlTiming.maximumFanCount,
              Set(indexes).count == indexes.count,
              indexes.allSatisfy({ (0..<FanControlTiming.maximumFanCount).contains($0) }),
              rpms.allSatisfy({ $0.isFinite && $0 >= 0 })
        else {
            reply(false, Self.invalidRequest("Fan indexes and RPM values must be a matching list of valid, non-negative numbers"))
            return
        }
        let targets = Dictionary(uniqueKeysWithValues: zip(indexes, rpms))
        // 调用方的连接要在进入队列前取，队列里的 current() 已经不是它
        let caller = NSXPCConnection.current().map(ObjectIdentifier.init)
        performWrite("setFanTargets", takesControl: true, caller: caller, reply: reply) { driver in
            try driver.setTargets(targets)
        }
    }

    func getBuildVersion(reply: @escaping @Sendable (String) -> Void) {
        reply(launchBuild)
    }

    func restoreAutomatic(
        reply: @escaping @Sendable (Bool, String?) -> Void
    ) {
        let caller = NSXPCConnection.current().map(ObjectIdentifier.init)
        // 交还可能排在一次长解锁后面（比如刚选预设就退出）：让解锁马上放弃并回滚，交还不用干等它解完
        let abort = unlockAbort
        abort.beginHandBack()
        performWrite("restoreAutomatic", takesControl: false, caller: caller, onStart: { abort.endHandBack() },
                     reply: reply) { driver in
            try driver.restoreAutomatic()
        }
    }

    /// 串行执行一次硬件写入，并记录耗时和真实错误
    /// （客户端回复超时后就看不到这些了）。
    private func performWrite(
        _ operation: StaticString,
        takesControl: Bool,
        caller: ObjectIdentifier?,
        onStart: (@Sendable () -> Void)? = nil,
        reply: @escaping @Sendable (Bool, String?) -> Void,
        _ body: @escaping @Sendable (FanHardwareDriver) throws -> Void
    ) {
        hardwareQueue.async {
            onStart?()
            let start = Date()
            guard !self.isShuttingDown else {
                reply(false, "The fan control service is shutting down")
                return
            }
            if takesControl, self.isSystemSleeping || self.unlockAbort.isSet {
                reply(false, HelperControlFailure(
                    code: .systemSleeping,
                    message: "The Mac is going to sleep; macOS has the fans"
                ).encodedReply())
                return
            }
            do {
                let driver = try self.connectedDriver()
                if takesControl {
                    self.controllingConnections.insert(caller ?? ObjectIdentifier(self))
                }
                try body(driver)
                if !takesControl {
                    self.controllingConnections.removeAll()
                }
                let elapsed = Date().timeIntervalSince(start)
                Self.log.notice("\(operation, privacy: .public) succeeded in \(elapsed, format: .fixed(precision: 2))s")
                reply(true, nil)
            } catch {
                if !takesControl {
                    // 交还没成功，风扇可能还在手动：这个连接断开时（比如 App 退出）再交还一次，睡眠前也要交还
                    self.controllingConnections.insert(caller ?? ObjectIdentifier(self))
                }
                let elapsed = Date().timeIntervalSince(start)
                Self.log.error("\(operation, privacy: .public) failed after \(elapsed, format: .fixed(precision: 2))s: \(error.localizedDescription, privacy: .public)")
                reply(false, Self.failureReply(error, durationMS: Int(elapsed * 1000)))
            }
        }
    }

    /// 硬件错误带结构化内容，App 据此显示自己语言的原因。
    private static func failureReply(_ error: Error, durationMS: Int? = nil) -> String {
        guard let hardware = error as? FanHardwareError else { return error.localizedDescription }
        return hardware.controlFailure(durationMS: durationMS).encodedReply()
    }

    private static func invalidRequest(_ message: String) -> String {
        HelperControlFailure(code: .invalidRequest, message: message).encodedReply()
    }

    private func connectedDriver() throws -> FanHardwareDriver {
        if let driver { return driver }
        let newDriver = try makeDriver(unlockAbort)
        driver = newDriver
        return newDriver
    }

    /// 只允许与服务自己同一个团队签名的 Fanito App 连接。
    /// 未签名或 ad-hoc 的服务没有团队，此时不信任任何客户端。
    private static func clientRequirementText(teamID: String?) -> String? {
        guard let teamID, !teamID.isEmpty else { return nil }
        return "anchor apple generic and identifier \"\(FanitoService.appBundleID)\" " +
            "and certificate leaf[subject.OU] = \"\(teamID)\""
    }
}
