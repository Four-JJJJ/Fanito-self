import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt
import os

/// powerd 通过 IOPMConnection 发来的能力位。
/// 真正的系统睡眠是 `.cpu` 被清掉；只熄屏进入 DarkWake 时 `.cpu` 仍在，不算睡眠。
nonisolated struct SystemPowerCapabilities: OptionSet, Sendable, Equatable {
    let rawValue: UInt32

    init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    static let cpu = Self(rawValue: 0x0001)
    static let video = Self(rawValue: 0x0002)
    static let audio = Self(rawValue: 0x0004)
    static let network = Self(rawValue: 0x0008)
    static let disk = Self(rawValue: 0x0010)
    static let earlyWake = Self(rawValue: 0x8000)
    static let sleepWakeInterest: Self = [.cpu, .video, .audio, .network, .disk]
}

/// 醒来的方式：后台 DarkWake 还是用户全唤醒。
nonisolated enum SystemPowerWakeKind: Equatable, Sendable {
    case dark
    case full
}

/// 从电源管理观察到的睡眠和唤醒。
nonisolated enum SystemPowerEvent: Equatable, Sendable {
    case willSleep
    case didWake(SystemPowerWakeKind)
}

/// 纯状态机：区分「全唤醒转 DarkWake（仍醒着）」和「真正的系统睡眠」。
nonisolated struct SystemPowerStateMachine: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case awake
        case sleeping
        case darkWakeAfterSleep
    }

    private(set) var phase: Phase = .awake

    init() {}

    mutating func handle(capabilities: SystemPowerCapabilities) -> SystemPowerEvent? {
        guard !capabilities.contains(.earlyWake) else { return nil }

        if !capabilities.contains(.cpu) {
            guard phase != .sleeping else { return nil }
            phase = .sleeping
            return .willSleep
        }

        let isFullWake = capabilities.contains(.video)
        switch phase {
        case .awake:
            return nil
        case .sleeping:
            phase = isFullWake ? .awake : .darkWakeAfterSleep
            return .didWake(isFullWake ? .full : .dark)
        case .darkWakeAfterSleep:
            guard isFullWake else { return nil }
            phase = .awake
            return .didWake(.full)
        }
    }

    mutating func handleLegacySleep() -> SystemPowerEvent {
        phase = .sleeping
        return .willSleep
    }

    mutating func handleLegacyWake() -> SystemPowerEvent {
        phase = .awake
        return .didWake(.full)
    }
}

/// IOPMConnection 的私有接口，用 dlsym 在运行时解析；缺失时退回 IORegisterForSystemPower。
nonisolated struct IOPMConnectionAPI {
    typealias EventHandler = @convention(c) (
        UnsafeMutableRawPointer?,
        OpaquePointer,
        UInt32,
        UInt32
    ) -> Void

    private typealias CreateFn = @convention(c) (
        CFString,
        UInt32,
        UnsafeMutablePointer<OpaquePointer?>
    ) -> IOReturn
    private typealias SetNotificationFn = @convention(c) (
        OpaquePointer,
        UnsafeMutableRawPointer?,
        EventHandler
    ) -> IOReturn
    private typealias RunLoopFn = @convention(c) (
        OpaquePointer,
        CFRunLoop,
        CFString
    ) -> IOReturn
    private typealias AcknowledgeFn = @convention(c) (
        OpaquePointer,
        UInt32
    ) -> IOReturn
    private typealias ReleaseFn = @convention(c) (OpaquePointer) -> IOReturn

    let create: (CFString, UInt32, UnsafeMutablePointer<OpaquePointer?>) -> IOReturn
    let setNotification: (OpaquePointer, UnsafeMutableRawPointer?, EventHandler) -> IOReturn
    let scheduleWithRunLoop: (OpaquePointer, CFRunLoop, CFString) -> IOReturn
    let unscheduleFromRunLoop: (OpaquePointer, CFRunLoop, CFString) -> IOReturn
    let acknowledgeEvent: (OpaquePointer, UInt32) -> IOReturn
    let release: (OpaquePointer) -> IOReturn

    init(
        create: @escaping (CFString, UInt32, UnsafeMutablePointer<OpaquePointer?>) -> IOReturn,
        setNotification: @escaping (OpaquePointer, UnsafeMutableRawPointer?, EventHandler) -> IOReturn,
        scheduleWithRunLoop: @escaping (OpaquePointer, CFRunLoop, CFString) -> IOReturn,
        unscheduleFromRunLoop: @escaping (OpaquePointer, CFRunLoop, CFString) -> IOReturn,
        acknowledgeEvent: @escaping (OpaquePointer, UInt32) -> IOReturn,
        release: @escaping (OpaquePointer) -> IOReturn
    ) {
        self.create = create
        self.setNotification = setNotification
        self.scheduleWithRunLoop = scheduleWithRunLoop
        self.unscheduleFromRunLoop = unscheduleFromRunLoop
        self.acknowledgeEvent = acknowledgeEvent
        self.release = release
    }

    static func resolveSystem() -> IOPMConnectionAPI? {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let createSym = dlsym(defaultHandle, "IOPMConnectionCreate"),
              let setNotifSym = dlsym(defaultHandle, "IOPMConnectionSetNotification"),
              let scheduleSym = dlsym(defaultHandle, "IOPMConnectionScheduleWithRunLoop"),
              let unscheduleSym = dlsym(defaultHandle, "IOPMConnectionUnscheduleFromRunLoop"),
              let ackSym = dlsym(defaultHandle, "IOPMConnectionAcknowledgeEvent"),
              let releaseSym = dlsym(defaultHandle, "IOPMConnectionRelease")
        else { return nil }

        let createFn = unsafeBitCast(createSym, to: CreateFn.self)
        let setNotifFn = unsafeBitCast(setNotifSym, to: SetNotificationFn.self)
        let scheduleFn = unsafeBitCast(scheduleSym, to: RunLoopFn.self)
        let unscheduleFn = unsafeBitCast(unscheduleSym, to: RunLoopFn.self)
        let ackFn = unsafeBitCast(ackSym, to: AcknowledgeFn.self)
        let releaseFn = unsafeBitCast(releaseSym, to: ReleaseFn.self)

        return IOPMConnectionAPI(
            create: { createFn($0, $1, $2) },
            setNotification: { setNotifFn($0, $1, $2) },
            scheduleWithRunLoop: { scheduleFn($0, $1, $2) },
            unscheduleFromRunLoop: { unscheduleFn($0, $1, $2) },
            acknowledgeEvent: { ackFn($0, $1) },
            release: { releaseFn($0) }
        )
    }
}

/// 在当前 run loop 上转发真正的系统睡眠和唤醒。
/// 优先用 IOPMConnection，睡眠通知要等回调返回并确认后系统才继续睡。
nonisolated final class SystemPowerObserver {
    typealias LegacyRegistration = (
        UnsafeMutableRawPointer?, UnsafeMutablePointer<IONotificationPortRef?>?, IOServiceInterestCallback?,
        UnsafeMutablePointer<io_object_t>?
    ) -> io_connect_t

    enum LegacyMessage: Equatable {
        case canSleep
        case willSleep
        case wake

        init?(messageType: UInt32) {
            switch messageType {
            // iokit_common_msg() 的值，Swift 导入不了这些宏
            case 0xE000_0270: self = .canSleep
            case 0xE000_0280: self = .willSleep
            // will-power-on 和 has-powered-on 都算，跳过其一也能解除写入限制
            case 0xE000_0320, 0xE000_0300: self = .wake
            default: return nil
            }
        }
    }

    enum Transport: Equatable {
        case stopped
        case capabilityConnection
        case legacySystemPower
    }

    private enum ActiveTransport {
        case stopped
        case capabilityConnection(connection: OpaquePointer, runLoop: CFRunLoop)
        case legacySystemPower(
            runLoop: CFRunLoop,
            source: CFRunLoopSource,
            rootPort: io_connect_t,
            notifyPort: IONotificationPortRef,
            notifier: io_object_t
        )
    }

    private let log: Logger
    private let name: String
    private let onEvent: (SystemPowerEvent) -> Void
    private let capabilityAPI: IOPMConnectionAPI?
    private let registerLegacy: LegacyRegistration
    private let allowPowerChange: (io_connect_t, Int) -> Void

    private var stateMachine = SystemPowerStateMachine()
    private var activeTransport: ActiveTransport = .stopped

    var transport: Transport {
        switch activeTransport {
        case .stopped: .stopped
        case .capabilityConnection: .capabilityConnection
        case .legacySystemPower: .legacySystemPower
        }
    }

    private var legacyRootPort: io_connect_t {
        if case .legacySystemPower(_, _, let rootPort, _, _) = activeTransport {
            return rootPort
        }
        return IO_OBJECT_NULL
    }

    init(
        name: String,
        capabilityAPI: IOPMConnectionAPI? = IOPMConnectionAPI.resolveSystem(),
        registerLegacy: @escaping LegacyRegistration = IORegisterForSystemPower,
        allowPowerChange: @escaping (io_connect_t, Int) -> Void = { _ = IOAllowPowerChange($0, $1) },
        onEvent: @escaping (SystemPowerEvent) -> Void
    ) {
        self.log = Logger(subsystem: name, category: "power")
        self.name = name
        self.capabilityAPI = capabilityAPI
        self.registerLegacy = registerLegacy
        self.allowPowerChange = allowPowerChange
        self.onEvent = onEvent
    }

    @discardableResult
    func start() -> Bool {
        guard transport == .stopped else { return true }
        guard let runLoop = CFRunLoopGetCurrent() else { return false }
        if startCapabilityConnection(on: runLoop) {
            return true
        }
        log.notice("IOPMConnection unavailable for \(self.name, privacy: .public); falling back to IORegisterForSystemPower")
        return startLegacyPowerRegistration(on: runLoop)
    }

    func stop() {
        switch activeTransport {
        case .stopped:
            return
        case .capabilityConnection(let connection, let runLoop):
            if let api = capabilityAPI {
                _ = api.unscheduleFromRunLoop(connection, runLoop, CFRunLoopMode.commonModes.rawValue)
                _ = api.release(connection)
            }
        case .legacySystemPower(let runLoop, let source, let rootPort, let notifyPort, var notifier):
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            Self.releaseLegacyResources(rootPort: rootPort, notifyPort: notifyPort, notifier: &notifier)
        }
        activeTransport = .stopped
        stateMachine = SystemPowerStateMachine()
    }

    deinit {
        stop()
    }

    func handleCapabilityNotification(
        connection: OpaquePointer?,
        token: UInt32,
        rawCapabilities: UInt32
    ) {
        let capabilities = SystemPowerCapabilities(rawValue: rawCapabilities)
        if let event = stateMachine.handle(capabilities: capabilities) {
            onEvent(event)
        }
        if token != 0, let connection, let api = capabilityAPI {
            _ = api.acknowledgeEvent(connection, token)
        }
    }

    func handleLegacyMessage(_ messageType: UInt32, argument: UnsafeMutableRawPointer?) {
        let notificationID = Int(bitPattern: argument)
        switch LegacyMessage(messageType: messageType) {
        case .canSleep:
            allowPowerChange(legacyRootPort, notificationID)
        case .willSleep:
            onEvent(stateMachine.handleLegacySleep())
            allowPowerChange(legacyRootPort, notificationID)
        case .wake:
            onEvent(stateMachine.handleLegacyWake())
        case nil:
            break
        }
    }

    private func startCapabilityConnection(on runLoop: CFRunLoop) -> Bool {
        guard let api = capabilityAPI else { return false }
        var created: OpaquePointer?
        let createStatus = api.create(
            name as CFString,
            SystemPowerCapabilities.sleepWakeInterest.rawValue,
            &created
        )
        guard createStatus == kIOReturnSuccess, let connection = created else { return false }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let notifyStatus = api.setNotification(connection, context) { context, connection, token, capabilities in
            guard let context else { return }
            Unmanaged<SystemPowerObserver>.fromOpaque(context).takeUnretainedValue()
                .handleCapabilityNotification(connection: connection, token: token, rawCapabilities: capabilities)
        }
        guard notifyStatus == kIOReturnSuccess else {
            _ = api.release(connection)
            return false
        }

        let mode = CFRunLoopMode.commonModes.rawValue
        let scheduleStatus = api.scheduleWithRunLoop(connection, runLoop, mode)
        guard scheduleStatus == kIOReturnSuccess else {
            _ = api.unscheduleFromRunLoop(connection, runLoop, mode)
            _ = api.release(connection)
            return false
        }

        activeTransport = .capabilityConnection(connection: connection, runLoop: runLoop)
        return true
    }

    private func startLegacyPowerRegistration(on runLoop: CFRunLoop) -> Bool {
        let context = Unmanaged.passUnretained(self).toOpaque()
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = IO_OBJECT_NULL
        let rootPort = registerLegacy(context, &notifyPort, { context, _, messageType, argument in
            guard let context else { return }
            Unmanaged<SystemPowerObserver>.fromOpaque(context).takeUnretainedValue()
                .handleLegacyMessage(messageType, argument: argument)
        }, &notifier)
        guard rootPort != IO_OBJECT_NULL, notifier != IO_OBJECT_NULL, let notifyPort,
              let source = IONotificationPortGetRunLoopSource(notifyPort)?.takeUnretainedValue() else {
            Self.releaseLegacyResources(rootPort: rootPort, notifyPort: notifyPort, notifier: &notifier)
            return false
        }
        CFRunLoopAddSource(runLoop, source, .commonModes)
        activeTransport = .legacySystemPower(
            runLoop: runLoop,
            source: source,
            rootPort: rootPort,
            notifyPort: notifyPort,
            notifier: notifier
        )
        return true
    }

    private static func releaseLegacyResources(
        rootPort: io_connect_t,
        notifyPort: IONotificationPortRef?,
        notifier: inout io_object_t
    ) {
        if notifier != IO_OBJECT_NULL { IODeregisterForSystemPower(&notifier) }
        if let notifyPort { IONotificationPortDestroy(notifyPort) }
        if rootPort != IO_OBJECT_NULL { IOServiceClose(rootPort) }
    }
}

/// 两路监听都不可用时禁止接管，待系统服务恢复后再放行。
@MainActor
final class PowerMonitoring {
    private let observer: SystemPowerObserver
    private let schedule: (Timer) -> Void

    init(observer: SystemPowerObserver, schedule: @escaping (Timer) -> Void = { RunLoop.main.add($0, forMode: .common) }) {
        self.observer = observer
        self.schedule = schedule
    }

    func start(_ readiness: @escaping @MainActor (Bool) -> Void) {
        let ready = observer.start()
        readiness(ready)
        guard !ready else { return }
        let timer = Timer(timeInterval: 15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.start(readiness) }
        }
        timer.tolerance = 1
        schedule(timer)
    }
}
