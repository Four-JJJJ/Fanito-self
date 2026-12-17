import Foundation
import os
import Synchronization

final class FanitoHelperService: NSObject, NSXPCListenerDelegate, Sendable {
    private static let log = Logger(subsystem: FanitoService.helperBundleID, category: "service")
    private let hardwareQueue = DispatchQueue(label: "\(FanitoService.helperBundleID).hardware")
    private let abort = UnlockAbort()
    private let protection: FanProtection
    private let recovery: FanRecoveryStore?
    private let makeDriver: @Sendable (UnlockAbort) throws -> FanHardwareDriver
    private let now: @Sendable () -> TimeInterval
    private let clientRequirement = FanitoService.clientRequirement(teamID: OwnCodeSignature.teamIdentifier())
    let launchBuild: String

    // 不持有会话锁访问驱动。SMC 阻塞期间也能续租、撤销、处理断连。
    private let hardware = Mutex<FanHardwareDriver?>(nil)
    private let state: Mutex<State>

    private struct State {
        var sessions: [UUID: FanTranscript] = [:]
        var generation: UInt64 = 0
        var owner: UUID?
        var phase = ControlPhase.released
        var expires: TimeInterval = 0
        var sample: SampleStamp?
        var targets: [Int: Float] = [:]
        var modes: [Int: Int] = [:]
        var fault: String?
        var sleeping = false
        var shuttingDown = false
        var checking = false
        var orphanRelease = false
        var retries = 0
        var retryAt: TimeInterval = 0
        var timer: DispatchSourceTimer?
        var powerReady: Bool
        var idleSince: TimeInterval

        var active: Bool { phase == .controlled || phase == .applying }
        var idle: Bool { sessions.isEmpty && phase == .released && !checking }
        func canExit(at time: TimeInterval) -> Bool { idle && time - idleSince >= 60 }

        mutating func reschedule(at time: TimeInterval) {
            guard let timer else { return }
            if active || phase == .recoveryRequired || phase == .releasing {
                timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
            } else if idle {
                timer.schedule(deadline: .now() + max(0, idleSince + 60 - time), leeway: .milliseconds(500))
            } else {
                timer.schedule(deadline: .distantFuture)
            }
        }

        func receipt(_ request: ControlRequest, for session: FanSession,
                     rejection: ControlRejection? = nil, failure: HelperControlFailure? = nil,
                     rollbackFailed: Bool = false, duration: Int = 0) -> ControlReceipt {
            let other = owner != nil && owner != session.lease
            return ControlReceipt(requestID: request.requestID, build: session.build, lease: session.lease,
                                  generation: session.generation, phase: other ? .released : phase,
                                  targets: other ? [:] : targets, modes: other ? [:] : modes,
                                  rejection: rejection, failure: failure, rollbackFailed: rollbackFailed,
                                  fault: fault, durationMS: duration, sample: other ? nil : sample)
        }
    }

    init(recovery: FanRecoveryStore? = nil, powerReady: Bool = true, protection: FanProtection,
         makeDriver: @escaping @Sendable (UnlockAbort) throws -> FanHardwareDriver = { try FanHardwareDriver(abort: $0) },
         launchBuild: String = HelperLaunchBuild.read(
            executableURL: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
         ), now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.recovery = recovery
        self.protection = protection
        self.makeDriver = makeDriver
        self.launchBuild = HelperLaunchBuild.sanitized(launchBuild)
        self.now = now
        state = Mutex(State(powerReady: powerReady, idleSince: now()))
        super.init()
    }

    func run() {
        let listener = NSXPCListener(machServiceName: FanitoService.helperBundleID)
        listener.delegate = self
        state.withLock { state in
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "\(FanitoService.helperBundleID).lease"))
            timer.setEventHandler { [weak self] in self?.poll() }
            state.timer = timer
            state.reschedule(at: now())
            timer.resume()
        }
        listener.resume()
        withExtendedLifetime(listener) { RunLoop.current.run() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let clientRequirement else { return false }
        connection.setCodeSigningRequirement(clientRequirement)
        return exportSession(to: connection)
    }

    func exportSession(to connection: NSXPCConnection) -> Bool {
        let session = makeSession(uid: connection.effectiveUserIdentifier)
        connection.exportedInterface = NSXPCInterface(with: FanitoHelperProtocol.self)
        connection.exportedObject = session
        let disconnected: @Sendable () -> Void = { [weak self, lease = session.lease] in
            self?.clientDidDisconnect(lease)
        }
        connection.invalidationHandler = disconnected
        connection.interruptionHandler = disconnected
        connection.resume()
        return true
    }

    func makeSession(uid: uid_t) -> FanSession {
        state.withLock { state in
            let lease = UUID()
            state.generation &+= 1
            state.sessions[lease] = FanTranscript()
            if state.phase == .released { state.reschedule(at: now()) }
            return FanSession(lease: lease, generation: state.generation, uid: uid, service: self)
        }
    }

    func clientDidDisconnect(_ lease: UUID) {
        state.withLock { state in
            guard state.sessions.removeValue(forKey: lease) != nil else { return }
            if state.owner == lease { revoke(&state) }
            if state.idle {
                state.idleSince = now()
                state.reschedule(at: state.idleSince)
            }
        }
    }

    func handle(_ command: FanCommand, _ request: ControlRequest, from session: FanSession, reply: @escaping FanReply) {
        let lease = session.lease
        let result: ControlReceipt? = state.withLock { state in
            let time = now()
            if state.active && time >= state.expires { revoke(&state) }
            guard request.version == ControlRequest.currentVersion else { return state.receipt(request, for: session, rejection: .incompatible) }
            guard !state.shuttingDown else { return state.receipt(request, for: session, rejection: .shuttingDown) }
            guard var transcript = state.sessions[lease] else {
                return state.receipt(request, for: session, rejection: .leaseExpired)
            }
            if command == .hello {
                state.sessions[lease]?.verified = true
                return state.receipt(request, for: session)
            }
            guard transcript.verified, request.lease == lease, request.generation == session.generation else {
                return state.receipt(request, for: session, rejection: .invalidRequest)
            }
            if command == .status { return state.receipt(request, for: session) }
            if let index = transcript.entries.firstIndex(where: { $0.request.requestID == request.requestID }) {
                let entry = transcript.entries[index]
                guard entry.command == command, entry.request == request else {
                    return state.receipt(request, for: session, rejection: .invalidRequest)
                }
                if let receipt = entry.receipt { return receipt }
                state.sessions[lease]?.entries[index].waiting.append(reply)
                return nil
            }
            guard request.sequence > transcript.sequence else {
                return state.receipt(request, for: session, rejection: .staleSequence)
            }
            transcript.sequence = request.sequence
            transcript.entries.append(.init(command: command, request: request, waiting: [reply]))
            state.sessions[lease] = transcript
            let result = admit(command, request, session, at: time, state: &state)
            if let result { _ = state.sessions[lease]?.finish(result) }
            return result
        }
        if let result { reply(result) }
    }

    private func admit(_ command: FanCommand, _ request: ControlRequest, _ session: FanSession,
                       at time: TimeInterval, state: inout State) -> ControlReceipt? {
        let lease = session.lease
        if let owner = state.owner, owner != lease {
            return state.receipt(request, for: session, rejection: .ownedByAnotherSession)
        }
        if command == .release {
            if state.phase == .releasing { return state.receipt(request, for: session, rejection: .busy) }
            state.owner = lease
            if state.phase == .released { state.orphanRelease = true }
            revoke(&state, request: request, session: session)
            return nil
        }
        if state.sleeping { return state.receipt(request, for: session, rejection: .sleeping) }
        if state.phase == .recoveryRequired { return state.receipt(request, for: session, rejection: .recoveryRequired) }
        if state.fault != nil && !(command == .acquire && request.explicit) {
            return state.receipt(request, for: session, rejection: .protectionTriggered)
        }
        if command == .acquire {
            guard state.phase == .released else { return state.receipt(request, for: session, rejection: .busy) }
        } else {
            guard state.active, state.owner == lease else {
                return state.receipt(request, for: session, rejection: .leaseExpired)
            }
            if command == .apply && state.phase == .applying {
                return state.receipt(request, for: session, rejection: .busy)
            }
        }
        guard state.powerReady else { return state.receipt(request, for: session, rejection: .protectionUnavailable) }
        if command != .renew {
            let targets = request.targets
            guard (1...FanControlTiming.maximumFanCount).contains(targets.count),
                  Set(targets.keys) == Set(0..<targets.count),
                  targets.values.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                return state.receipt(request, for: session, rejection: .invalidRequest)
            }
        }
        guard let sample = request.sample,
              (0...FanControlTiming.maximumSampleAge).contains(time - sample.capturedAt) else {
            return state.receipt(request, for: session, rejection: .staleSample)
        }
        if let old = state.sessions[lease]?.lastSample {
            let newer = sample.epoch > old.epoch || (sample.epoch == old.epoch && sample.sampleID > old.sampleID)
            guard (newer && sample.capturedAt > old.capturedAt) || (command == .apply && sample == old) else {
                return state.receipt(request, for: session, rejection: .staleSample)
            }
        }
        let priorFault = state.fault
        if command == .acquire {
            if let fault = protection.checkPressure(now: time, acquiring: true) {
                state.fault = fault
                revoke(&state)
                return state.receipt(request, for: session, rejection: Self.rejection(for: fault))
            }
            state.fault = nil
            state.owner = lease
        }
        if sample != state.sample {
            state.sessions[lease]?.lastSample = sample
            state.sample = sample
            state.expires = time + FanControlTiming.leaseTTL
        }
        if command == .renew { return state.receipt(request, for: session) }
        state.phase = .applying
        DecisionLog.shared.record(DecisionEvent(phase: .applying, requestID: request.requestID, sample: sample,
                                               targets: request.targets))
        if command == .acquire { state.reschedule(at: time) }
        hardwareQueue.async {
            self.write(request, session, acquiring: command == .acquire, priorFault: priorFault, started: time)
        }
        return nil
    }

    private static func rejection(for fault: String) -> ControlRejection {
        fault.hasSuffix("Unavailable") ? .protectionUnavailable : .protectionTriggered
    }

    private func write(_ request: ControlRequest, _ session: FanSession, acquiring: Bool,
                       priorFault: String?, started: TimeInterval) {
        var failure: HelperControlFailure?
        var fault: String?
        var rollbackFailed = false
        var targets: [Int: Float] = [:]
        var modes: [Int: Int] = [:]
        hardware.withLock { driver in
            do {
                if driver == nil { driver = try makeDriver(abort) }
                guard let driver else { throw FanHardwareError.modeKeyMissing }
                guard !abort.isSet else { throw FanHardwareError.interrupted }
                let checkedAt = now()
                fault = protection.checkHardware(driver: driver, now: checkedAt, acquiring: acquiring)
                if fault == nil {
                    var nextCheck = checkedAt + 1
                    try driver.setTargets(request.targets, beforeWrite: { mode, targets in
                        try recovery?.prepare(targets: targets, mode: mode)
                    }, checkHotspot: { [now, protection] driver in
                        // 解锁轮询占用硬件队列，不能等整批结束后才检查热点。
                        let time = now()
                        guard time >= nextCheck else { return }
                        nextCheck = time + 1
                        fault = protection.checkHotspot(driver: driver, now: time)
                        if fault != nil { throw FanHardwareError.interrupted }
                    })
                    if priorFault != nil { try recovery?.clearFault() }
                    targets = driver.confirmedTargets
                    modes = driver.confirmedModes
                    protection.confirmed(targets: targets, now: now())
                }
            } catch {
                if fault == nil { failure = Self.failure(error) }
                rollbackFailed = driver?.needsAutomaticRestore == true
                modes = driver?.confirmedModes ?? [:]
                if !rollbackFailed {
                    do { try recovery?.clear() } catch { rollbackFailed = true }
                }
            }
        }
        let elapsed = Int((now() - started) * 1000)
        let (receipt, replies) = state.withLock { state -> (ControlReceipt, [FanReply]) in
            state.modes = modes
            var rejection: ControlRejection?
            if failure != nil && state.fault == nil { state.fault = priorFault }
            if let fault {
                state.fault = fault
                rejection = Self.rejection(for: fault)
                revoke(&state)
            } else if state.phase == .releasing {
                if failure == nil { rejection = state.fault == nil ? .leaseExpired : .protectionTriggered }
            } else if failure != nil {
                finishRelease(&state, failed: rollbackFailed)
            } else if now() >= state.expires {
                rejection = .leaseExpired
                revoke(&state)
            } else {
                state.phase = .controlled
                state.targets = targets
            }
            var receipt = state.receipt(request, for: session, rejection: rejection,
                                        failure: failure, rollbackFailed: rollbackFailed, duration: elapsed)
            // 解锁期间可续租，写入回执仍应对应产生目标的那一帧。
            receipt.sample = request.sample
            return (receipt, state.sessions[session.lease]?.finish(receipt) ?? [])
        }
        for reply in replies { reply(receipt) }
    }

    private static func failure(_ error: Error) -> HelperControlFailure {
        if let error = error as? FanHardwareError { return error.controlFailure() }
        Self.log.error("Recovery record error: \(String(describing: error), privacy: .private)")
        return HelperControlFailure(code: .handBackRefused, message: "Recovery record unavailable")
    }

    // 撤销和入队在同一临界区，避免上个持有者的迟到断开误伤下个会话。
    private func revoke(_ state: inout State, request: ControlRequest? = nil, session: FanSession? = nil) {
        guard state.phase != .releasing, state.phase != .released || request != nil || state.fault != nil else { return }
        let force = state.orphanRelease
        state.phase = .releasing
        abort.beginHandBack()
        DecisionLog.shared.record(DecisionEvent(phase: .releasing, requestID: request?.requestID,
                                               sample: state.sample, targets: state.targets, fault: state.fault))
        hardwareQueue.async { self.releaseHardware(force: force, request: request, session: session) }
    }

    private func releaseHardware(force: Bool, request: ControlRequest?, session: FanSession?) {
        let started = now()
        var failure: HelperControlFailure?
        var modes: [Int: Int] = [:]
        var fault = state.withLock { $0.fault }
        hardware.withLock { driver in
            do {
                // 活跃驱动已知本次接管范围，不能让磁盘损坏挡住硬件交还。
                if let driver, driver.needsAutomaticRestore {
                    try driver.restoreAutomatic()
                } else if let pending = try recovery?.pending() {
                    if driver == nil { driver = try makeDriver(abort) }
                    try driver?.restoreAutomatic(owned: Set(pending.fans), mode: pending.mode)
                } else if force {
                    if driver == nil { driver = try makeDriver(abort) }
                    try driver?.restoreAutomatic()
                }
            } catch {
                failure = Self.failure(error)
            }
            modes = driver?.confirmedModes ?? [:]
            // 保护锁独立于写入凭据，即使交还失败也要留下原因。
            do {
                if let fault {
                    try recovery?.saveFault(fault)
                } else {
                    fault = try recovery?.loadFault()
                }
                if failure == nil { try recovery?.clear() }
            } catch {
                if failure == nil { failure = Self.failure(error) }
            }
        }
        let (receipt, replies) = state.withLock { state -> (ControlReceipt, [FanReply]) in
            abort.endHandBack()
            state.fault = fault
            state.modes = modes
            let sample = state.sample
            finishRelease(&state, failed: failure != nil)
            let elapsed = Int((now() - started) * 1000)
            if let request, let session {
                var receipt = state.receipt(request, for: session, failure: failure, duration: elapsed)
                receipt.sample = sample
                return (receipt, state.sessions[session.lease]?.finish(receipt) ?? [])
            }
            return (ControlReceipt(requestID: UUID(), phase: state.phase, modes: modes,
                                   failure: failure, fault: state.fault, durationMS: elapsed, sample: sample), [])
        }
        if replies.isEmpty { DecisionLog.shared.record(receipt) }
        for reply in replies { reply(receipt) }
    }

    private func finishRelease(_ state: inout State, failed: Bool) {
        let time = now()
        if failed {
            state.phase = .recoveryRequired
            let delays: [TimeInterval] = [1, 2, 5, 60]
            state.retryAt = time + delays[state.retries]
            state.retries = min(state.retries + 1, delays.count - 1)
        } else {
            protection.reset()
            state.owner = nil
            state.orphanRelease = false
            state.sample = nil
            state.targets.removeAll()
            state.phase = .released
            state.idleSince = time
            state.retries = 0
        }
        state.reschedule(at: time)
    }

    func recoverBeforeListening() {
        guard recovery != nil else { return }
        state.withLock { state in
            abort.beginHandBack()
            state.phase = .releasing
            hardwareQueue.async { self.releaseHardware(force: false, request: nil, session: nil) }
        }
        waitForHardware()
    }

    func poll() {
        state.withLock { state in
            let time = now()
            if state.timer != nil && state.idle {
                if state.canExit(at: time) { exit(EXIT_SUCCESS) }
                state.reschedule(at: time)
                return
            }
            if state.phase == .recoveryRequired {
                if state.fault == nil { state.fault = protection.checkPressure(now: time) }
                if time >= state.retryAt { revoke(&state) }
            } else if state.active {
                if let fault = protection.checkPressure(now: time) {
                    state.fault = fault
                    revoke(&state)
                } else if time >= state.expires {
                    revoke(&state)
                }
            }
            if (state.phase == .controlled || state.phase == .recoveryRequired) && !state.checking {
                state.checking = true
                hardwareQueue.async { self.checkHardware() }
            }
        }
    }

    private func checkHardware() {
        let fault = hardware.withLock { driver in
            driver.flatMap { protection.checkHardware(driver: $0, now: now()) }
        }
        state.withLock { state in
            state.checking = false
            if let fault, state.fault == nil {
                state.fault = fault
                if state.active { revoke(&state) }
            }
        }
    }

    func setPowerReady(_ ready: Bool) {
        state.withLock { state in
            state.powerReady = ready
            if !ready { revoke(&state) }
        }
    }

    func prepareForSleep() {
        state.withLock { state in
            state.sleeping = true
            revoke(&state)
        }
        waitForHardware()
    }

    func systemDidWake() {
        state.withLock { $0.sleeping = false }
    }

    @discardableResult
    func restoreForShutdown() -> Bool {
        state.withLock { state in
            state.shuttingDown = true
            revoke(&state)
        }
        waitForHardware()
        if phase == .recoveryRequired {
            state.withLock { revoke(&$0) }
            waitForHardware()
        }
        return phase == .released
    }

    func waitForHardware() { hardwareQueue.sync {} }

    var phase: ControlPhase { state.withLock { $0.phase } }

    func canExit(at time: TimeInterval) -> Bool {
        state.withLock { $0.canExit(at: time) }
    }
}
