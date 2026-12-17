import AppKit
import Combine
import Foundation
import os

/// 风扇控制的唯一入口：模式、预设、手动转速和「交还 macOS」。界面只读取这里的 `@Published` 状态并调用方法。
///
/// 控制按「期望状态 + 对账」组织：`mode` 和由它算出的目标转速是期望；写入、交还的确认结果和每次采样读到的
/// 模式键是实际。`reconcile()` 比较两者，需要时发起一次写入或交还，同一时刻只有一笔在途。采样、操作结束、
/// 期望变化、退避到期都会触发对账，所以失败重试、唤醒恢复、连接重置、被 macOS 收回后重新接管都走同一条路。
@MainActor
final class FanController: ObservableObject {
    // MARK: - 类型

    /// 后台服务（写风扇需要的特权助手）的状态。
    enum ServiceState: Equatable {
        /// 正在检查。
        case checking
        /// 还没安装。
        case notInstalled
        /// 已注册，等用户在「登录项」里批准。
        case requiresApproval
        /// 可用。
        case ready
        /// 不可用，附原因（含错误码）。
        case unavailable(String)
        /// App 在 DMG（只读卷）或 App Translocation 里，要先拖进「应用程序」再打开。
        case needsApplicationsFolder
    }

    /// 当前的控制模式。
    enum Mode: Equatable {
        /// 交给 macOS 自己调节。
        case automatic
        /// 按某个预设的温度曲线调速。
        case preset(CoolingPresetID)
        /// 手动固定转速。
        case manual
    }

    // MARK: - 服务

    /// 后台服务状态。
    @Published private(set) var serviceState: ServiceState = .checking

    /// 安装并注册后台服务。需要用户在系统设置的「登录项」里批准时会自动打开该页。
    /// 服务已注册但连不上（`.unavailable`）时，先注销再重新注册，换一个新的服务进程。
    func installService() {
        // 在 DMG、App Translocation 里不注册，免得把临时路径记成服务路径
        guard !serviceManager.runsFromTemporaryLocation else {
            serviceState = .needsApplicationsFolder
            return
        }
        var isUnavailable = false
        if case .unavailable = serviceState { isUnavailable = true }
        serviceState = .checking
        if isUnavailable, serviceManager.refresh() == .enabled {
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await lifecycle.reinstall()
                } catch {
                    serviceState = .unavailable(error.localizedDescription)
                    return
                }
                if serviceManager.refresh() == .requiresApproval { serviceManager.openSettings() }
                refreshServiceStatus()
            }
            return
        }
        do {
            try serviceManager.register()
            serviceManager.markCurrentBundleRegistered()
        } catch {
            let registration = serviceManager.refresh()
            // 已经注册过会抛错，但状态是好的，不算失败
            if registration != .enabled && registration != .requiresApproval {
                lastError = Self.describe(error, FanitoLocalization.string("Couldn't install the fan control service:"))
            }
        }
        if serviceManager.refresh() == .requiresApproval { serviceManager.openSettings() }
        refreshServiceStatus()
    }

    /// 打开系统设置里的「登录项」页，供用户批准服务。
    func openLoginItemsSettings() {
        serviceManager.openSettings()
    }

    /// 重新检查服务状态：先读系统里的注册状态，已启用再确认服务进程真的能连上。
    /// 在启动、面板打开、从系统设置回到 Fanito 时调用。
    /// `reverify`：已确认可用也再连一次（连接被重置后用）。
    func refreshServiceStatus(reverify: Bool = false) {
        lastServiceRefresh = uptime
        switch lifecycle.refresh() {
        case .enabled:
            if reverify || !lifecycle.canWrite { verifyService() }
            return
        case .requiresApproval:
            serviceState = .requiresApproval
        case .notRegistered:
            serviceState = serviceManager.runsFromTemporaryLocation ? .needsApplicationsFolder : .notInstalled
        case .unavailable:
            serviceState = .unavailable(FanitoLocalization.string("The system reported an unknown service status."))
        }
        if controlEngaged { markRecovery() }
    }

    // MARK: - 模式

    /// 当前模式。
    @Published private(set) var mode: Mode
    var phase: ControlPhase { state.phase }
    var confirmedTargets: [Int: Int] { state.confirmedTargets }
    var isControlling: Bool { phase == .controlled }
    var activeMode: Mode { isControlling ? mode : .automatic }
    var isApplying: Bool { phase == .applying || phase == .releasing }
    var manualRemaining: TimeInterval? { manualUntil.map { max(0, $0 - uptime) } }
    var hasControlActivity: Bool { activity != nil }
    var onFreshSampleNeeded: (() -> Void)?
    var onFanFault: (() -> Void)?

    /// 最近一次失败的原因，带具体原因和错误码；成功后为 nil。
    @Published private(set) var lastError: String?

    /// 交还 macOS。
    func selectAutomatic() { setMode(.automatic) }

    /// 切到某个预设；预设不存在时忽略。
    func selectPreset(_ id: CoolingPresetID) {
        guard preset(for: id) != nil else { return }
        setMode(.preset(id))
    }

    /// 切到手动模式，使用当前保存的手动转速。
    func selectManual() { setMode(.manual) }

    /// 清掉错误提示。
    func clearError() {
        lastError = nil
        errorKind = nil
        dismissedError = nil
    }

    /// 用户在面板或设置里关掉提示：同一条提示在用户换请求、或原因变了之前不再弹出
    /// （等批准、读不全风扇这类提示每次采样都会重报）。
    func dismissError() {
        guard !state.releaseRequired else { return }
        let message = lastError
        clearError()
        dismissedError = message
    }

    // MARK: - 手动转速

    /// 手动百分比 0…100：0% 是风扇最低转速，100% 是最高转速。同步时所有风扇用它。
    @Published private(set) var manualPercent: Double
    /// 「两个风扇一起调」。
    @Published private(set) var syncManualFans: Bool
    /// 不同步时每个风扇各自的百分比，键是 `FanUsage.index`。
    @Published private(set) var manualFanPercents: [Int: Double]

    /// 设置统一的手动百分比；同步关闭时也会把所有风扇一并设成这个值。
    func setManualPercent(_ percent: Double) {
        manualPercent = Self.clampedPercent(percent)
        if !syncManualFans {
            for index in fans.map(\.index) { manualFanPercents[index] = manualPercent }
        }
        persistManual()
        if mode == .manual { userChangedTargets() }
    }

    /// 设置某个风扇的手动百分比（仅同步关闭时有意义）。
    func setManualPercent(_ percent: Double, forFan index: Int) {
        manualFanPercents[index] = Self.clampedPercent(percent)
        persistManual()
        if mode == .manual { userChangedTargets() }
    }

    /// 开关「两个风扇一起调」。关闭时各风扇从当前统一值开始；打开时统一值取第一个风扇的值。
    func setSyncManualFans(_ isSynced: Bool) {
        guard isSynced != syncManualFans else { return }
        if isSynced {
            if let first = fans.first { manualPercent = manualPercent(forFan: first.index) }
        } else {
            // 两个风扇都从当前统一值开始，不恢复之前各自的旧值
            for fan in fans { manualFanPercents[fan.index] = manualPercent }
        }
        syncManualFans = isSynced
        persistManual()
        if mode == .manual { userChangedTargets() }
    }

    /// 某个风扇实际使用的手动百分比：同步时是统一值，否则是它自己的值。
    func manualPercent(forFan index: Int) -> Double {
        syncManualFans ? manualPercent : (manualFanPercents[index] ?? manualPercent)
    }

    // MARK: - 交还 macOS

    /// 手动模式保持多久后自动交还 macOS；预设按温度曲线调速，不计时。
    @Published var automaticRestoreDuration: AutomaticRestoreDuration {
        didSet {
            defaults.set(automaticRestoreDuration.rawValue, forKey: FanPreferenceKey.automaticRestoreDuration)
            if mode == .manual { scheduleHandBack() }
        }
    }
    /// 到这个时间自动交还 macOS；只在手动模式有值，其余模式或「不自动交还」时为 nil。
    @Published private(set) var handBackDeadline: Date?
    /// 启动 Fanito 时的行为。
    @Published var launchBehavior: FanLaunchBehavior {
        didSet { defaults.set(launchBehavior.rawValue, forKey: FanPreferenceKey.launchBehavior) }
    }

    /// 退出前交还 macOS，由 App 的 `applicationShouldTerminate` 调用。确认交还后 `completion(true)`；
    /// 交还失败或超时就说明原因，让用户选「仍然退出」或「取消」。注销、关机、重启时不提示，直接退出。
    /// 不清除上次模式，下次启动按「启动行为」恢复。
    func handBackBeforeQuit(isSystemShutdown: Bool, requiresConfirmation: Bool = false, completion: @escaping (Bool) -> Void) {
        isQuitting = true
        guard needsHandBackAtQuit else {
            completion(true)
            return
        }
        state.supersede()
        state.beginRelease()
        reconcileTask?.cancel()
        handBackTask?.cancel()
        lockoutTask?.cancel()
        let client = helper
        let timeout = handBackTimeout(isSystemShutdown: isSystemShutdown)
        let disabled = lifecycle.refresh() != .enabled
        Task { [weak self] in
            guard let self else { completion(false); return }
            let failure = disabled ? Self.disabledWarning : await Self.restore(client, timeout: timeout)
            guard let failure else {
                confirmHandedBack()
                completion(true)
                return
            }
            Self.log.error("Hand-back at quit failed: \(failure, privacy: .private)")
            quitHandBackFailed = true
            if !requiresConfirmation && (isSystemShutdown || isSystemPoweringOff || confirmQuitAfterHandBackFailure(failure)) {
                completion(true)
                return
            }
            isQuitting = false
            quitHandBackFailed = false
            mode = .automatic
            cancelLockoutRetry()
            scheduleHandBack()
            restoreFailed(failure, token: state.token)
            completion(false)
        }
    }

    /// 交还失败时问用户是否仍然退出，返回 true 表示「仍然退出」。测试里换成不弹窗的假实现。
    private static var disabledWarning: String {
        FanitoLocalization.string("The fan control service is off, but the fans are still in manual mode.")
    }

    lazy var confirmQuitAfterHandBackFailure: (String) -> Bool = { [weak self] failure in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = FanitoLocalization.string("The fans couldn't be handed back to macOS")
        let disabled = self?.lifecycle.refresh() != .enabled
        alert.informativeText = disabled ? failure : FanitoLocalization.format(
            "%@ After Fanito quits, the fan control service tries once more.", failure
        )
        if disabled { alert.addButton(withTitle: FanitoLocalization.string("Open Login Items")) }
        alert.addButton(withTitle: FanitoLocalization.string("Quit Anyway"))
        alert.addButton(withTitle: FanitoLocalization.string("Cancel"))
        let answer = alert.runModal()
        if disabled, answer == .alertFirstButtonReturn { self?.openLoginItemsSettings() }
        return answer == (disabled ? .alertSecondButtonReturn : .alertFirstButtonReturn)
    }

    /// App 终止时的兜底（没经过 `handBackBeforeQuit` 的退出）：同步交还，最多等 `quitFallbackTimeout` 秒；
    /// 等不到时 App 退出会断开连接，服务在控制者断开时自己再交还一次。
    func handBackForQuit() {
        reconcileTask?.cancel()
        handBackTask?.cancel()
        lockoutTask?.cancel()
        guard !quitHandBackFailed, needsHandBackAtQuit, lifecycle.refresh() == .enabled else { return }
        if helper.restoreAutomaticBlocking(timeout: Self.quitFallbackTimeout) {
            state.transition(to: .released)
            setMayHoldFans(false)
        } else {
            Self.log.error("Hand-back at quit was not confirmed in time")
        }
    }

    private var needsHandBackAtQuit: Bool {
        controlEngaged || mayHoldFans
    }

    /// 退出时等交还确认的最长时间：刚选模式就退出时，服务会先中止在途的解锁并回滚交还一次，
    /// 再执行这次交还，所以按两次交还的最坏耗时再多留几秒。
    static let quitHandBackTimeout: TimeInterval = FanControlTiming.handBackWorstCase * 2 + 3
    /// 终止通知里的兜底交还只能阻塞主线程，等得短一些。
    static let quitFallbackTimeout: TimeInterval = 4
    /// 关机、重启、注销时等交还确认的上限：控制服务收到终止信号时自己会交还，
    /// 这里等久了反而会让系统提示 Fanito 阻止关机。
    static let shutdownHandBackTimeout: TimeInterval = 4

    /// 系统已经发出关机 / 重启 / 注销通知。
    private var isSystemPoweringOff = false

    func noteSystemPowerOff() { isSystemPoweringOff = true }

    func handBackTimeout(isSystemShutdown: Bool) -> TimeInterval {
        isSystemShutdown || isSystemPoweringOff ? Self.shutdownHandBackTimeout : Self.quitHandBackTimeout
    }

    // MARK: - 预设

    /// 全部预设：内置在前，自定义在后。
    var presets: [FanPreset] {
        BuiltInCoolingPreset.allCases.compactMap { preset(for: .builtIn($0)) }
            + customPresets.compactMap { preset(for: .custom($0.id)) }
    }

    var customPresets: [CustomCoolingPreset] { presetStore.customPresets }

    func createPreset() -> CoolingPresetID? { presetStore.createPreset() }

    func deletePreset(_ id: CoolingPresetID) {
        guard !id.isBuiltIn else { return }
        if mode == .preset(id) { selectAutomatic() }
        if lockoutResumable == .preset(id) { cancelLockoutRetry() }
        presetStore.deletePreset(id)
    }

    @discardableResult
    func renamePreset(_ id: CoolingPresetID, to name: String) -> CustomPresetRules.NameProblem? {
        presetStore.renamePreset(id, to: name)
    }

    func curve(for id: CoolingPresetID) -> FanCurveProfile? { presetStore.curve(for: id) }

    func updateCurve(_ curve: FanCurveProfile, for id: CoolingPresetID) {
        let previous = self.curve(for: id)
        let changedSource = previous?.sensor != curve.sensor || previous?.aggregation != curve.aggregation
        guard presetStore.updateCurve(curve, for: id), mode == .preset(id) else { return }
        appliedPercent = nil
        if changedSource {
            // 切换传感器不能借旧来源的温度续期。
            refreshThermalDemand()
            requestFreshSample()
        }
        userChangedTargets()
    }

    /// 恢复出厂曲线；自定义预设恢复成新建时的均衡曲线。
    func resetToFactory(_ id: CoolingPresetID) {
        let factory = id.builtInPreset?.factoryCurve ?? BuiltInCoolingPreset.balanced.factoryCurve
        updateCurve(factory, for: id)
    }

    /// 曲线是否已经是出厂形状。
    func hasFactoryCurve(_ id: CoolingPresetID) -> Bool {
        let factory = id.builtInPreset?.factoryCurve ?? BuiltInCoolingPreset.balanced.factoryCurve
        return curve(for: id)?.hasSameShape(as: factory) == true
    }

    // MARK: - 当前调节状态

    // 下面五项每次采样都变：面板和设置都关着时照常更新、但不通知界面，关着的面板就不跟着重绘

    /// 最近一次采样里检测到的风扇（含最低 / 最高 / 目标转速、是否手动）。
    private(set) var fans: [FanUsage] = [] { willSet { liveDataWillChange() } }
    /// 最近一次的温度读数。
    private(set) var temperatureReading: FanTemperatureReading? { willSet { liveDataWillChange() } }
    /// 正在运行的预设按其温度来源算出的温度；不在预设模式或读不到时为 nil。
    private(set) var controlTemperature: Double? { willSet { liveDataWillChange() } }
    /// 正在运行的预设曲线在当前温度下的百分比（0…100）；不在预设模式时为 nil。
    private(set) var curveOutputPercent: Double? { willSet { liveDataWillChange() } }
    /// 每个风扇的目标转速，顺序与 `fans` 一致；风扇读不到最低 / 最高转速时该项为 nil。
    /// 自动模式下为空数组。
    private(set) var targetRPMs: [Double?] = [] { willSet { liveDataWillChange() } }

    private var showsLiveData = false

    /// 面板或设置打开、关上时由 App 调用；打开时把关着期间的最新值一次给界面，不播动画
    func setShowsLiveData(_ shows: Bool) {
        guard showsLiveData != shows else { return }
        showsLiveData = shows
        if shows { objectWillChange.send() }
    }

    private func liveDataWillChange() {
        if showsLiveData { objectWillChange.send() }
    }

    /// 任意预设当前温度下的输出百分比，供曲线编辑器标「现在」点；读不到温度时为 nil。
    func outputPercent(for id: CoolingPresetID) -> (celsius: Double, percent: Double)? {
        guard let profile = curve(for: id), let observation = observation(for: id) else { return nil }
        return (observation.celsius, profile.percent(at: observation.celsius))
    }

    func isOverheating(for id: CoolingPresetID) -> Bool { observation(for: id)?.overheating == true }


    private func observation(for id: CoolingPresetID) -> FanCurveObservation? {
        guard let frame, let result = curve(for: id)?.observation(in: frame),
              result.stamp.capturedAt >= max(wakeUptime, requestedAt), result.stamp.capturedAt <= uptime else { return nil }
        return result
    }

    func update(with snapshot: SystemSnapshot) {
        guard !isQuitting else { return }
        if checkTemperatureTimeout() || checkLeaseTimeout() { return }
        guard snapshot.sampledAt >= max(wakeUptime, requestedAt) else { return }
        if isPausedForSleep {
            if isInDarkWake { storeReadings(from: snapshot) }
            return
        }
        if let current = snapshot.thermalFrame {
            guard current.stamp.capturedAt >= max(wakeUptime, requestedAt), state.acceptFrame(current.stamp, now: uptime) else {
                reconcile()
                return
            }
        }
        storeReadings(from: snapshot)
        helper.setExpectedFanCount(knownFanCount)
        pollServiceStatus()
        if needsInitialApply { restoreLastModeAtLaunch() }
        if state.releaseRequired && lifecycle.registration != .enabled {
            if sampleConfirmsReleased { confirmHandedBack() } else { markRecovery() }
            return
        }
        if case .preset(let id) = mode, !needsInitialApply, serviceState == .ready {
            guard curve(for: id) != nil else { selectAutomatic(); return }
            if let reading = observation(for: id) {
                guard deviceBinding.accepts(reading, explicit: explicitSelection) else {
                    giveUp(message: FanitoLocalization.string("The drive changed. Select the preset again."), lockout: false)
                    return
                }
                if controlEngaged { observeTemperature(reading.stamp) }
            }
            stepCurve(for: id)
        } else {
            if case .preset = mode { appliedPercent = nil }
            recomputeTargets()
        }
        reconcile(targetsUpdated: true)
        renewLeaseIfNeeded()
        if mode != .automatic {
            var actual: [Int: Double] = [:]
            for fan in fans { actual[fan.index] = fan.revolutionsPerMinute }
            let reading: FanCurveObservation?
            if case .preset(let id) = mode { reading = observation(for: id) } else { reading = nil }
            DecisionLog.shared.record(DecisionEvent(
                phase: phase, sample: reading?.stamp ?? frame?.stamp, source: mode == .manual ? "manual" : reading?.source,
                rawPercent: rawCurvePercent, limitedPercent: appliedPercent, actualRPMs: actual
            ))
        }
    }

    private var rawCurvePercent: Double? {
        guard case .preset(let id) = mode, let controlTemperature else { return nil }
        return curve(for: id)?.percent(at: controlTemperature)
    }

    private func storeReadings(from snapshot: SystemSnapshot) {
        fans = snapshot.power.fans
        knownFanCount = max(knownFanCount, snapshot.power.reportedFanCount, fans.count)
        forceTestSet = snapshot.power.fanForceTestSet
        forceTestCapability = snapshot.power.forceTestCapability
        frame = snapshot.thermalFrame
        temperatureReading = FanTemperatureReading(snapshot: snapshot)
    }

    // MARK: - 换算

    /// 百分比换成转速：0% = 最低转速，100% = 最高转速。
    static func rpm(forPercent percent: Double, minimumRPM: Double, maximumRPM: Double) -> Double {
        FanRPMScale.rpm(forPercent: percent, minimumRPM: minimumRPM, maximumRPM: maximumRPM)
    }

    /// 转速换成百分比。
    static func percent(forRPM rpm: Double, minimumRPM: Double, maximumRPM: Double) -> Double {
        FanRPMScale.percent(forRPM: rpm, minimumRPM: minimumRPM, maximumRPM: maximumRPM)
    }

    // MARK: - 内部状态

    @Published private var presetStore: PresetStore
    private let lifecycle: ServiceLifecycle
    private var frame: ThermalFrame?
    private var requestedAt: TimeInterval = 0
    private var deviceBinding = SSDControlBinding()
    private var manualUntil: TimeInterval?
    private var explicitSelection = false
    private var fault: String?
    private var renewing = false
    private var leaseTask: Task<Void, Never>?
    private var activity: ControlActivity?
    private var state = ControlStateMachine() {
        didSet {
            if state.leaseDeadline == nil, oldValue.leaseDeadline != nil {
                leaseTask?.cancel()
                leaseTask = nil
            }
            if state.phase != oldValue.phase {
                DecisionLog.shared.record(DecisionEvent(phase: phase))
                if (phase == .applying || phase == .controlled) && !isPausedForSleep {
                    if activity == nil { activity = ControlActivity() }
                } else {
                    activity = nil
                }
            }
            if state.phase != oldValue.phase || state.confirmedTargets != oldValue.confirmedTargets {
                objectWillChange.send()
            }
        }
    }
    private var controlEngaged: Bool { state.engaged }

    private var handBackTask: Task<Void, Never>?

    // 后端运行状态
    private let helper: FanHelperControlling
    private let serviceManager: FanServiceControlling
    /// 偏好存储；测试传入临时的，不碰用户真实的设置。
    private let defaults: UserDefaults
    private var powerObserver: PowerMonitoring?
    private var observers: [NSObjectProtocol] = []
    private var isPausedForSleep = false
    /// 暂停期间系统已 DarkWake（比如无显示器的 Mac 被远程唤醒）：这时用户亲自操作才解除暂停。
    private var isInDarkWake = false
    var onWake: (() -> Void)?
    private var wakeUptime: TimeInterval = 0
    private var checkingWakeEpoch: Int?
    /// 手动倒计时暂停时剩下的秒数（睡眠中，或风扇被交还而手动期望还在）；手动重新确认生效时接着走。
    private var pausedHandBackRemaining: TimeInterval?
    /// 退出流程已接手交还，对账不再发起操作。
    private var isQuitting = false
    /// 退出前的交还失败了、用户选了仍然退出：终止时不再阻塞重试一次。
    private var quitHandBackFailed = false

    // 实际状态
    /// 这台 Mac 的风扇数（SMC 报告的和读到过的取大）；某次采样少了风扇（转速没读到）时不拿它下发。
    private var knownFanCount = 0
    /// 采样从什么时候开始一直读不全（缺风扇、缺转速范围、缺温度）；接管前一直读不全才提示。
    private var incompleteReadingSince: TimeInterval?
    /// 最近一次采样里 Ftst 是否置位；本次运行里读到过 Ftst 的 Mac，读不到时不当作已清零。
    private var forceTestSet: Bool?
    private var forceTestCapability: KeyCapability = .unknown

    // 对账
    private var reconcileTask: Task<Void, Never>?
    // 曲线
    /// 预设模式经滞后和步长限制后的实际输出百分比。
    private var appliedPercent: Double?
    /// 硬件确认过的预设输出百分比；曲线的滞后、步长和「是否重写」都以它为准，失败后清空。
    /// 设置里的曲线编辑器用它画「现在」的实际转速。
    private(set) var confirmedPercent: Double?
    private var lastCurveStepUptime: TimeInterval = 0
    private var temperatureTimeoutTask: Task<Void, Never>?

    // 服务、启动
    private var needsInitialApply = false
    private var lastServiceRefresh: TimeInterval = 0
    private var isVerifyingService = false

    // 被 SMC 拒绝后的后台重试
    private var lockoutTask: Task<Void, Never>?
    private var lockoutResumable: Mode?
    private var lockoutReason: String?
    private var lockoutStartedUptime: TimeInterval = 0
    private var lockoutAttempts = 0
    /// 这一轮重试里，是否有后台尝试真的被 SMC 拒绝；没有就不能建议用户重启。
    private var lockoutAttemptRefused = false
    /// 最近一次后台尝试被跳过的原因（睡眠中、服务没就绪、没温度）。
    private var lockoutSkipReason: String?
    private var lockoutNextDelay: TimeInterval = 0
    private var inLockoutAttempt = false

    /// 放弃接管的原因；要等确认交还后才对用户说「已交还」。
    private var pendingHandBackReason: String?
    /// 当前提示的来源，成功时只撤掉对应的那类提示。
    private var errorKind: ErrorKind?
    /// 用户刚关掉的提示；同一条不再弹出，换了原因或成功后清掉。
    private var dismissedError: String?

    /// 参数只给测试用：传入假的服务客户端、注册管理和临时偏好存储，不连真实系统服务、不碰用户的设置。
    init(
        helper: FanHelperControlling? = nil,
        serviceManager: FanServiceControlling? = nil,
        defaults: UserDefaults = .standard,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.clock = clock
        self.sleep = sleep
        self.helper = helper ?? FanHelperClient()
        self.serviceManager = serviceManager ?? FanServiceManager()
        self.defaults = defaults

        lifecycle = ServiceLifecycle(helper: self.helper, manager: self.serviceManager, now: clock())
        let store = PresetStore(defaults: defaults)
        presetStore = store
        let custom = store.customPresets

        let validIDs = Set(
            BuiltInCoolingPreset.allCases.map { CoolingPresetID.builtIn($0) } + custom.map { .custom($0.id) }
        )
        let percent = Self.clampedPercent(defaults.object(forKey: FanPreferenceKey.manualPercent) as? Double ?? 50)
        manualPercent = percent
        syncManualFans = defaults.object(forKey: FanPreferenceKey.syncManualFans) as? Bool ?? true
        var perFan: [Int: Double] = [:]
        for (key, value) in defaults.dictionary(forKey: FanPreferenceKey.manualFanPercents) ?? [:] {
            if let index = Int(key), let value = value as? Double { perFan[index] = Self.clampedPercent(value) }
        }
        manualFanPercents = perFan

        automaticRestoreDuration = (defaults.object(forKey: FanPreferenceKey.automaticRestoreDuration) as? Int)
            .flatMap(AutomaticRestoreDuration.init(rawValue:)) ?? .oneHour
        let behavior = defaults.string(forKey: FanPreferenceKey.launchBehavior)
            .flatMap(FanLaunchBehavior.init(rawValue:)) ?? .restoreLastMode
        launchBehavior = behavior

        var initial = Mode.automatic
        if behavior == .restoreLastMode, let saved = defaults.string(forKey: FanPreferenceKey.lastMode) {
            switch saved {
            case "manual":
                initial = .manual
            case "automatic":
                break
            default:
                if saved.hasPrefix("preset:"),
                   let id = CoolingPresetID(token: String(saved.dropFirst("preset:".count))),
                   validIDs.contains(id) {
                    initial = .preset(id)
                }
            }
        }
        mode = initial
        needsInitialApply = initial != .automatic
        state.transition(to: needsInitialApply ? .requested : .released)
        refreshThermalDemand()
        startBackend(observeSystem: helper == nil)
    }

    // MARK: - 私有

    private func preset(for id: CoolingPresetID) -> FanPreset? {
        let title: String
        switch id {
        case .builtIn(let builtIn):
            title = builtIn.title
        case .custom(let uuid):
            guard let custom = customPresets.first(where: { $0.id == uuid }) else { return nil }
            title = custom.name
        }
        guard let curve = curve(for: id) else { return nil }
        return FanPreset(id: id, title: title, curve: curve, isRunning: activeMode == .preset(id))
    }

    /// 临时位置跑不了服务（服务卡片已说明）：放弃跑不起来的模式，回到自动，不覆盖保存的上次模式，也不弹错误卡片。
    /// 已经接管过风扇时不动，交给正常的交还流程。
    private func abandonModeAtTemporaryLocation() {
        guard !controlEngaged else { return }
        needsInitialApply = false
        guard mode != .automatic else { return }
        mode = .automatic
        handBackTask?.cancel()
        manualUntil = nil
        handBackDeadline = nil
        recomputeTargets()
    }

    /// 用户选了一个模式：记成新的期望，交给对账去执行。
    private func setMode(_ newMode: Mode) {
        guard !isQuitting, newMode == .automatic || state.acceptsSelection else { return }
        resumeForUserActionInDarkWake()
        cancelLockoutRetry()
        clearError()
        needsInitialApply = false
        if newMode != .automatic {
            if let problem = serviceProblem() {
                // 服务没装或等批准：照样记下期望，服务一就绪就自动开始
                guard serviceState == .notInstalled || serviceState == .requiresApproval else {
                    showError(problem, kind: .service)
                    return
                }
            } else if serviceState == .needsApplicationsFolder {
                // 服务已注册但在临时位置用不了（构建号不一致）：说明原因，不记成期望
                showError(FanitoLocalization.string("Drag Fanito to the Applications folder, then open it again."), kind: .service)
                return
            } else if case .preset(let id) = newMode, controlEngaged,
                      frame.flatMap({ curve(for: id)?.observation(in: $0) }) == nil {
                // 切换前只看来源是否可用，新模式下发时再按本次请求时间检查读数。
                showError(FanitoLocalization.string("No temperature reading is available for this curve."), kind: .write)
                return
            }
        }
        if controlEngaged, newMode != .automatic { state.transition(to: .applying) }
        mode = newMode
        explicitSelection = newMode != .automatic
        if !controlEngaged { state.transition(to: newMode == .automatic ? .released : .requested) }
        pendingHandBackReason = nil
        state.beginRequest(.hard)
        // 明确选了自动就马上记下，下次启动不再接管；其余模式要等硬件确认后才记（见 persistConfirmedMode）
        if newMode == .automatic { persistConfirmedMode() }
        scheduleHandBack()
        resetCurveState()
        recomputeTargets()
        if newMode != .automatic, onFreshSampleNeeded != nil { requestFreshSample() }
        reconcile()
    }

    private func requestFreshSample() {
        requestedAt = uptime
        frame = nil
        appliedPercent = nil
        confirmedPercent = nil
        if isControlling { state.transition(to: .applying) }
        onFreshSampleNeeded?()
    }

    /// 手动转速、同步开关、曲线被用户改了：马上按新目标写一次，失败就交还。
    /// 换一代请求：还在途的旧目标写入失败时不算在新目标头上。
    private func userChangedTargets() {
        guard !state.releaseRequired, !isQuitting else { return }
        resumeForUserActionInDarkWake()
        if isControlling { state.transition(to: .applying) }
        state.beginRequest(.hard)
        reconcile()
    }

    /// DarkWake 时用户亲自操作（选模式、调转速）：解除睡眠暂停，让这次操作正常下发。
    /// 采样、计时器这类自动流程不走这里，仍然保持暂停。
    private func resumeForUserActionInDarkWake() {
        guard isPausedForSleep, isInDarkWake else { return }
        Self.log.notice("User action during dark wake: resuming control")
        isPausedForSleep = false
        isInDarkWake = false
        wakeUptime = uptime
        frame = nil
        checkWakeSession()
        onWake?()
    }

    private static func persistedToken(for mode: Mode) -> String {
        switch mode {
        case .automatic: "automatic"
        case .manual: "manual"
        case .preset(let id): "preset:\(id.token)"
        }
    }

    /// 按当前模式重设「交还 macOS」的截止时间和计时。只有手动模式计时，而且从硬件确认进入手动时才开始
    /// （服务等批准、解锁要等的时间不算）；`remaining` 用于睡眠后接着剩余时间走，睡眠时间不算在手动时长里。
    private func scheduleHandBack(remaining: TimeInterval? = nil) {
        handBackTask?.cancel()
        handBackTask = nil
        if remaining == nil { pausedHandBackRemaining = nil }
        guard mode == .manual, remaining != nil || activeMode == .manual,
              let total = automaticRestoreDuration.seconds else {
            manualUntil = nil
            handBackDeadline = nil
            return
        }
        let seconds = remaining ?? total
        manualUntil = uptime + seconds
        handBackDeadline = Date().addingTimeInterval(seconds)
        handBackTask = Task { [weak self, sleep] in
            try? await sleep(seconds)
            guard !Task.isCancelled else { return }
            self?.selectAutomatic()
        }
    }

    /// 重新计算控制温度、曲线输出和每个风扇的目标转速。
    private func recomputeTargets() {
        switch mode {
        case .automatic:
            controlTemperature = nil
            curveOutputPercent = nil
            targetRPMs = []
        case .manual:
            controlTemperature = nil
            curveOutputPercent = nil
            targetRPMs = fans.map { rpm(forFan: $0, percent: manualPercent(forFan: $0.index)) }
        case .preset(let id):
            if let profile = curve(for: id), let celsius = currentTemperature(for: id) {
                // 优先用经过滞后和步长限制后的实际输出；还没有就取曲线值并记作当前输出
                let percent = appliedPercent ?? profile.percent(at: celsius)
                if appliedPercent == nil { appliedPercent = percent }
                controlTemperature = celsius
                curveOutputPercent = percent
                targetRPMs = fans.map { rpm(forFan: $0, percent: percent) }
            } else {
                controlTemperature = nil
                curveOutputPercent = appliedPercent
                targetRPMs = fans.map { fan in appliedPercent.flatMap { rpm(forFan: fan, percent: $0) } }
            }
        }
        refreshThermalDemand()
    }

    private func rpm(forFan fan: FanUsage, percent: Double) -> Double? {
        guard let minimum = fan.minimumRPM, let maximum = fan.maximumRPM, minimum.isFinite, minimum >= 0, maximum > minimum, maximum < 100_000 else { return nil }
        return FanRPMScale.rpm(forPercent: percent, minimumRPM: minimum, maximumRPM: maximum)
    }

    // MARK: - 后端：对账、下发、交还、睡眠唤醒

    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "fan-control")

    /// 控制服务的结构化失败写进日志：英文操作名 + 错误码字段，诊断时不用靠本地化文案判断。
    private static func logControlFailure(_ operation: String, _ error: Error) {
        guard let clientError = error as? HelperClientError else {
            let nsError = error as NSError
            log.error("Fan control failed: operation=\(operation, privacy: .public) domain=\(nsError.domain, privacy: .private) code=\(nsError.code)")
            return
        }
        if let failure = clientError.failure {
            log.error("""
                Fan control failed: operation=\(operation, privacy: .public) code=\(failure.code.rawValue, privacy: .public) \
                smcKey=\(failure.smcKey ?? "-", privacy: .public) resultCode=\(failure.resultCode.map { String($0) } ?? "-", privacy: .public) \
                fanIndex=\(failure.fanIndex.map { String($0) } ?? "-", privacy: .public) durationMS=\(failure.durationMS.map { String($0) } ?? "-", privacy: .public) \
                message=\(failure.message, privacy: .private)
                """)
        } else {
            let underlying = clientError.underlying
            log.error("""
                Fan control failed: operation=\(operation, privacy: .public) connectionFailure=\(clientError.isConnectionFailure) \
                timeout=\(clientError.isTimeout) domain=\(underlying?.domain ?? "-", privacy: .private) \
                code=\(underlying.map { String($0.code) } ?? "-", privacy: .public) message=\(clientError.message, privacy: .private)
                """)
        }
    }

    /// 提示的来源。
    private enum ErrorKind {
        case write
        case handBack
        case service
        case lockout
    }

    /// 唤醒后等这么久再重新下发：SMC 刚醒来时回答很慢。
    private static let wakeReapplyDelay: TimeInterval = 2
    private static let restoreRetryInterval: TimeInterval = 5
    /// 接管前采样一直读不全多久才提示（偶尔一次读不到不算）。
    private static let incompleteReadingNoticeDelay: TimeInterval = 10
    /// 已接管时采样一直读不全多久就交还 macOS：调速跟不上温度，和读不到温度的期限一样约 30 秒。
    private static let incompleteReadingGiveUpDelay: TimeInterval = 30
    /// 服务状态稳定后，每隔多久在采样里顺带复查一次注册状态；等待批准时更勤。
    private static let settledServiceStatusInterval: TimeInterval = 30
    private static let pendingServiceStatusInterval: TimeInterval = 2
    /// 被 SMC 拒绝后后台重试的间隔（最后一个重复）和总时长。
    private static let lockoutRetryDelays: [TimeInterval] = [30, 60, 120, 300]
    private static let lockoutRetryWindow: TimeInterval = 3_600
    /// 「Fanito 可能还占着风扇」：接管前置位，确认交还后清掉。跨运行保留，
    /// 上次退出没交还成功（或被强制结束）时，下次启动据此把留下的手动交还。
    private static let mayHoldFansKey = "fan.mayHoldFans"

    private let clock: () -> TimeInterval
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private var uptime: TimeInterval { clock() }

    private var mayHoldFans: Bool { defaults.bool(forKey: Self.mayHoldFansKey) }

    private func setMayHoldFans(_ value: Bool) {
        guard mayHoldFans != value else { return }
        defaults.set(value, forKey: Self.mayHoldFansKey)
        refreshThermalDemand()
    }

    /// 启动后台通道：服务连接、睡眠唤醒、终止、回到前台。
    private func startBackend(observeSystem: Bool) {
        helper.onConnectionReset = { [weak self] in
            Task { @MainActor [weak self] in self?.connectionDidReset() }
        }
        defer { refreshServiceStatus() }
        // 假服务由测试主动发送睡眠、唤醒与退出事件。
        guard observeSystem else { return }
        let observer = SystemPowerObserver(name: FanitoService.appBundleID) { [weak self] event in
            // 回调在主 run loop 上，直接进入主线程隔离
            MainActor.assumeIsolated { self?.handlePowerEvent(event) }
        }
        powerObserver = PowerMonitoring(observer: observer)
        powerObserver?.start { _ in }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handBackForQuit() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteSystemPowerOff() }
        })
        // 从系统设置批准服务后回到 Fanito，立刻刷新状态
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshServiceStatus() }
        })
        // 打开面板或设置窗口时窗口成为 key，顺带刷新（最多每 2 秒一次）
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.uptime - self.lastServiceRefresh >= Self.pendingServiceStatusInterval
                else { return }
                self.refreshServiceStatus()
            }
        })
    }

    // MARK: 对账

    /// 比较期望和实际，需要时发起一次写入或交还。
    private func reconcile(targetsUpdated: Bool = false) {
        if checkLeaseTimeout() { return }
        let releasing = mode == .automatic || state.releaseRequired
        guard !isPausedForSleep, (!needsInitialApply || state.releaseRequired), !isQuitting,
              checkingWakeEpoch == nil || releasing,
              state.canStartOperation(releasing: releasing) else { return }
        let now = uptime
        guard now >= state.nextAttempt else {
            scheduleReconcile(at: state.nextAttempt)
            return
        }
        if releasing {
            reconcileAutomatic()
        } else {
            if !targetsUpdated { recomputeTargets() }
            reconcileControl(now: now)
        }
    }

    /// 期望是交还 macOS：本次接管过、或上次运行留下的手动还在，就请求交还。
    private func reconcileAutomatic() {
        let residual = fans.contains { $0.isManual == true } || forceTestSet == true
        if !controlEngaged && !(mayHoldFans && residual) {
            if pendingHandBackReason != nil || (mayHoldFans && sampleConfirmsReleased) { confirmHandedBack() }
            return
        }
        guard lifecycle.refresh() == .enabled else {
            if sampleConfirmsReleased { confirmHandedBack() } else { markRecovery() }
            return
        }
        if !lifecycle.canWrite {
            if serviceState != .checking { verifyService() }
            return
        }
        startRestore()
    }

    private func markRecovery() {
        state.transition(to: .recoveryRequired)
        let text = fans.contains { $0.isManual == true } ? Self.disabledWarning :
            FanitoLocalization.string("The hand-back to macOS has not been confirmed.")
        showError(text, kind: .handBack)
    }

    private func reconcileControl(now: TimeInterval) {
        guard lifecycle.canWrite, serviceState == .ready else {
            if let problem = serviceProblem(), serviceState == .notInstalled || serviceState == .requiresApproval {
                showError(
                    problem + " " + FanitoLocalization.string("Your choice will start automatically once the service is ready."),
                    kind: .service
                )
            }
            return
        }
        var targets: [Int: Float] = [:]
        var missing: [Int] = []
        for (fan, rpm) in zip(fans, targetRPMs) {
            if let rpm, rpm.isFinite { targets[fan.index] = Float(max(rpm, 0)) } else { missing.append(fan.index + 1) }
        }
        // 读数不全（少了风扇、某只风扇的转速范围没读到、预设还没有温度）：等完整的读数，不拿残缺的数据下发，
        // 也不当成写入失败，已确认的状态保持不变，偶尔一次读不到不打扰。一批请求必须覆盖所有风扇，否则会把
        // 「只控制了一部分」当成功。还没接管时一直读不全就提示；已接管时调速跟不上温度，一直读不全就交还 macOS
        if let message = incompleteReadingProblem(targets: targets, missing: missing) {
            let since = incompleteReadingSince ?? now
            incompleteReadingSince = since
            if controlEngaged {
                if now - since >= Self.incompleteReadingGiveUpDelay { giveUp(message: message, lockout: false) }
            } else if now - since >= Self.incompleteReadingNoticeDelay {
                showError(message, kind: .write)
            }
            return
        }
        if let since = incompleteReadingSince {
            incompleteReadingSince = nil
            // 提示过读不全：读全后写一次，成功时撤掉提示
            if now - since >= Self.incompleteReadingNoticeDelay { state.forceWrite = true }
        }
        guard let stamp = safetyStamp else { return }
        if case .preset(let id) = mode {
            guard let reading = observation(for: id), now - reading.stamp.capturedAt <= FanControlTiming.maximumSampleAge else { return }
            guard deviceBinding.accepts(reading, explicit: explicitSelection) else {
                giveUp(message: FanitoLocalization.string("The drive changed. Select the preset again."), lockout: false)
                return
            }
        }
        let rounded = targets.mapValues { Int($0.rounded()) }
        switch state.drift(modes: fans.map(\.isManual), at: stamp.capturedAt) {
        case .abandon:
            giveUp(message: FanitoLocalization.string("macOS keeps taking the fans back from Fanito."), lockout: false)
            return
        case .repair:
            state.prepareRepair()
        case .none:
            guard state.forceWrite || !isControlling || rounded != state.lastRequest else { return }
        }
        startWrite(targets, sample: stamp)
    }

    private var safetyStamp: SampleStamp? {
        guard let frame, frame.stamp.capturedAt >= wakeUptime,
              (0...FanControlTiming.maximumSampleAge).contains(uptime - frame.stamp.capturedAt),
              frame.pressure != nil || [frame.cpu, frame.gpu].compactMap({ $0 }).contains(where: {
                  $0.stamp == frame.stamp
                      && ($0.quality == .measured || $0.quality == .estimated)
              }) else { return nil }
        return frame.stamp
    }

    /// 这次采样拿来下发还缺什么；读全了返回 nil。
    private func incompleteReadingProblem(targets: [Int: Float], missing: [Int]) -> String? {
        let present = Set(fans.map(\.index))
        let unread = (0..<knownFanCount).filter { !present.contains($0) }
        if !unread.isEmpty {
            return FanitoLocalization.format(
                "Fan %@ couldn't be read, so the fans can't all be controlled.",
                unread.map { String($0 + 1) }.joined(separator: ", ")
            )
        }
        if case .preset(let id) = mode, appliedPercent == nil, currentTemperature(for: id) == nil {
            return FanitoLocalization.string("No temperature reading is available for this curve.")
        }
        guard targets.isEmpty || !missing.isEmpty else { return nil }
        if fans.isEmpty || missing.isEmpty {
            return FanitoLocalization.string("No fan with a known speed range was found.")
        }
        return FanitoLocalization.format(
            "The speed range of fan %@ is unknown, so the fans can't all be controlled.",
            missing.map(String.init).joined(separator: ", ")
        )
    }

    /// 最近一次采样读全了所有风扇、每只的模式键都说不在手动，且 Ftst 已清零：确认风扇已在 macOS 手里，
    /// 和控制服务确认交还的条件一样。少一只风扇、模式键或 Ftst 没读到都不算，免得把没交还的当成已交还。
    private var sampleConfirmsReleased: Bool {
        !fans.isEmpty && fans.count >= knownFanCount && fans.allSatisfy { $0.isManual == false }
            && (forceTestCapability == .absent || forceTestSet == false)
    }

    /// 到时间再对账一次（失败退避、唤醒延迟）；不依赖采样节奏。
    private func scheduleReconcile(at time: TimeInterval) {
        reconcileTask?.cancel()
        let delay = max(0, time - uptime)
        reconcileTask = Task { [weak self, sleep] in
            try? await sleep(delay)
            guard !Task.isCancelled else { return }
            self?.reconcile()
        }
    }

    // MARK: 写入

    private func startWrite(_ targets: [Int: Float], sample: SampleStamp) {
        let token = state.token
        let sentAt = uptime
        let percent = appliedPercent
        let explicit = explicitSelection
        let connection = helper.connectionGeneration
        explicitSelection = false
        state.beginWrite(sample)
        if case .preset(let id) = mode, let reading = observation(for: id) { observeTemperature(reading.stamp) }
        setMayHoldFans(true)
        refreshThermalDemand()
        Task { [weak self, helper] in
            guard let self else { return }
            defer { state.endWrite(); reconcile() }
            guard lifecycle.canWrite, helper.connectionGeneration == connection,
                  token == state.token, !isQuitting else { return }
            do {
                let receipt = try await helper.apply(targets, sample: sample, explicit: explicit)
                guard lifecycle.canWrite, helper.connectionGeneration == connection, token == state.token,
                      !isQuitting, !state.releaseRequired, controlEngaged else { return }
                let actual = receipt.targets.compactMapValues { Int(exactly: $0.rounded()) }
                guard receipt.phase == .controlled, Set(actual.keys) == Set(targets.keys),
                      targets.keys.allSatisfy({ receipt.modes[$0] == 1 }) else {
                    giveUp(message: FanitoLocalization.string("Fan control was not confirmed."), lockout: false)
                    return
                }
                guard acknowledge(sample, sentAt: sentAt) else { return }
                writeSucceeded(actual, requested: targets.mapValues { Int($0.rounded()) }, percent: percent)
            } catch {
                Self.logControlFailure("apply", error)
                let clientError = error as? HelperClientError
                guard !isQuitting, token.epoch == state.token.epoch, !state.releaseRequired else { return }
                if handleTerminalError(clientError) { return }
                guard token == state.token, helper.connectionGeneration == connection else { return }
                writeFailed(
                    message: clientError?.userMessage ?? error.localizedDescription,
                    lockout: clientError?.indicatesSMCWriteLockout ?? false,
                    sleeping: clientError?.isSystemSleeping ?? false
                )
            }
        }
    }

    private func renewLeaseIfNeeded() {
        guard !renewing, !isQuitting, !isPausedForSleep, mode != .automatic, lifecycle.canWrite,
              phase == .controlled || phase == .applying,
              let stamp = safetyStamp, state.canRenew(with: stamp) else { return }
        let connection = helper.connectionGeneration
        let sentAt = uptime
        let token = state.token
        renewing = true
        state.sent(stamp)
        Task { [weak self, helper] in
            guard let self else { return }
            defer { renewing = false }
            guard token == state.token, lifecycle.canWrite, helper.connectionGeneration == connection else { return }
            do {
                let receipt = try await helper.renew(sample: stamp)
                if receipt.phase != .applying && receipt.phase != .controlled {
                    throw HelperClientError(receipt: receipt)
                }
                guard token == state.token, !isQuitting, lifecycle.canWrite, helper.connectionGeneration == connection,
                      phase == .applying || phase == .controlled else { return }
                _ = acknowledge(stamp, sentAt: sentAt)
            } catch {
                guard token == state.token, !isQuitting, !state.releaseRequired else { return }
                let error = error as? HelperClientError
                if !handleTerminalError(error) {
                    giveUp(message: error?.userMessage ?? FanitoLocalization.string("Fan control was not confirmed."), lockout: false)
                }
            }
        }
    }

    private func acknowledge(_ sample: SampleStamp, sentAt: TimeInterval) -> Bool {
        state.acknowledgeLease(sample, sentAt: sentAt, now: uptime)
        if checkLeaseTimeout() { return false }
        if leaseTask == nil { scheduleLeaseCheck() }
        return true
    }

    /// 仅撤销本地确认，定时器从不发续约。采样彻底停止时也不会一直显示运行中。
    private func scheduleLeaseCheck() {
        guard let deadline = state.leaseDeadline, deadline > uptime, !isQuitting, mode != .automatic else { return }
        let delay = max(0, deadline - uptime)
        leaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(50)) } catch { return }
            guard let self else { return }
            leaseTask = nil
            if !checkLeaseTimeout() { scheduleLeaseCheck() }
        }
    }

    private func checkLeaseTimeout() -> Bool {
        guard !isQuitting, !isPausedForSleep, !state.releaseRequired, mode != .automatic,
              state.leaseExpired(at: uptime) else { return false }
        state.transition(to: .unknown)
        giveUp(message: FanitoLocalization.string("Fan control was not confirmed."), lockout: false)
        return true
    }

    private func handleTerminalError(_ error: HelperClientError?) -> Bool {
        guard let error else { return false }
        if error.isTimeout {
            lifecycle.revoke()
            serviceState = .unavailable(error.userMessage)
            state.transition(to: .unknown)
            showError(error.userMessage, kind: .write)
            mode = .automatic
            scheduleHandBack()
            resetCurveState()
            recomputeTargets()
            cancelLockoutRetry()
            state.nextAttempt = uptime + Self.restoreRetryInterval
            if !state.writeInFlight { scheduleReconcile(at: state.nextAttempt) }
            return true
        }
        guard let receipt = error.receipt else { return false }
        if receipt.rejection == .ownedByAnotherSession {
            reconcileTask?.cancel()
            needsInitialApply = false
            pendingHandBackReason = nil
            mode = .automatic
            cancelLockoutRetry()
            scheduleHandBack()
            recomputeTargets()
            confirmHandedBack()
            showError(error.userMessage, kind: .write)
            return true
        }
        if receipt.fault != nil || receipt.rejection == .protectionTriggered {
            latchProtection(receipt)
            return true
        }
        if receipt.rollbackFailed || receipt.phase == .recoveryRequired || receipt.rejection == .recoveryRequired {
            giveUp(message: error.userMessage, lockout: false)
            return true
        }
        return false
    }

    private func latchProtection(_ receipt: ControlReceipt) {
        if fault != receipt.fault, receipt.fault?.hasPrefix("fan") == true { onFanFault?() }
        fault = receipt.fault
        cancelLockoutRetry()
        needsInitialApply = false
        state.supersede()
        mode = .automatic
        explicitSelection = false
        persistConfirmedMode()
        scheduleHandBack()
        resetCurveState()
        recomputeTargets()
        if receipt.phase == .released && !receipt.rollbackFailed {
            confirmHandedBack()
        } else {
            state.transition(to: .recoveryRequired)
            reconcile()
        }
        showError(FanitoLocalization.string("Fan protection stopped control. Check the fans and temperature before choosing a mode again."), kind: .write)
    }

    private func writeSucceeded(_ actual: [Int: Int], requested: [Int: Int], percent: Double?) {
        state.confirm(actual, requested: requested, at: uptime)
        fault = nil
        if mode != .automatic {
            confirmedPercent = percent
            persistConfirmedMode()
            // 手动确认生效：第一次从这时开始算保持时长，暂停过的接着剩余时间走
            if mode == .manual, handBackTask == nil {
                let remaining = pausedHandBackRemaining
                pausedHandBackRemaining = nil
                scheduleHandBack(remaining: remaining)
            }
        }
        clearError()
        if inLockoutAttempt {
            // 后台重试成功：恢复原来的模式，手动计时重新开始
            inLockoutAttempt = false
            lockoutTask?.cancel()
            lockoutResumable = nil
            lockoutReason = nil
            scheduleHandBack()
        }
    }

    private func writeFailed(message: String, lockout: Bool, sleeping: Bool) {
        state.transition(to: .unknown)
        confirmedPercent = nil
        appliedPercent = nil
        state.forceWrite = true
        if sleeping {
            // Mac 正在睡眠，风扇在 macOS 手里；醒来后会重新下发，不算失败也不报错
            Self.log.notice("Write refused: the Mac is going to sleep")
            state.nextAttempt = uptime + Self.wakeReapplyDelay
            return
        }
        Self.log.error("Fan write failed: \(message, privacy: .private)")
        if !state.shouldRetry(at: uptime) {
            giveUp(message: message, lockout: lockout)
            return
        }
        showError(message, kind: .write)
    }

    /// 放弃接管：期望改回自动、显示原因，对账会请求交还；确认交还后才告诉用户「已交还」。
    /// 被 SMC 拒绝（解锁一直不成功等）时，在后台按退避间隔自动重试原来的模式。
    private func giveUp(message: String, lockout: Bool) {
        let resumable = mode
        Self.log.error("Giving up fan control: mode=\(Self.persistedToken(for: resumable), privacy: .private) lockout=\(lockout) failures=\(self.state.failures) driftRepairs=\(self.state.driftRepairs)")
        // 后台重试里的失败由重试自己接着排下一次，不能取消它
        if !inLockoutAttempt { cancelLockoutRetry(keepAttempt: true) }
        mode = .automatic
        handBackTask?.cancel()
        handBackTask = nil
        manualUntil = nil
        handBackDeadline = nil
        explicitSelection = false
        resetCurveState()
        recomputeTargets()
        state.beginRequest(.hard)
        if inLockoutAttempt, lockout {
            // 后台尝试被 SMC 拒绝，不弹错误，排下一次
            lockoutAttemptRefused = true
            inLockoutAttempt = false
            pendingHandBackReason = nil
            scheduleNextLockoutAttempt()
        } else {
            // 后台尝试遇到不是锁定的失败（没回应、别的写入错误）：重试没有意义，停下并给出该错误
            if inLockoutAttempt {
                inLockoutAttempt = false
                cancelLockoutRetry()
            }
            showError(message, kind: .write)
            pendingHandBackReason = message
            if lockout, resumable != .automatic { startLockoutRetry(resuming: resumable) }
        }
        reconcile()
    }

    // MARK: 交还

    private func startRestore() {
        let token = state.token
        state.beginRelease()
        let client = helper
        Task { [weak self] in
            do {
                try await client.restoreAutomatic()
                self?.restoreSucceeded()
            } catch {
                if let clientError = error as? HelperClientError {
                    if clientError.receipt?.rejection == .ownedByAnotherSession {
                        _ = self?.handleTerminalError(clientError)
                        return
                    }
                    if clientError.isTimeout {
                        self?.lifecycle.revoke()
                        self?.serviceState = .unavailable(clientError.userMessage)
                    }
                }
                Self.logControlFailure("restoreAutomatic", error)
                self?.restoreFailed((error as? HelperClientError)?.userMessage ?? error.localizedDescription, token: token)
            }
        }
    }

    private func restoreSucceeded() {
        confirmHandedBack()
        reconcile()
    }

    private func restoreFailed(_ reason: String, token: ControlStateMachine.RequestToken) {
        state.releaseFailed(at: uptime)
        guard token == state.token else { reconcile(); return }
        pendingHandBackReason = nil
        showError(FanitoLocalization.format("Couldn't hand the fans back to macOS: %@", reason), kind: .handBack)
        scheduleReconcile(at: state.nextAttempt)
    }

    /// 硬件确认已经在 macOS 手里：更新状态，并把放弃接管的结果告诉用户。
    private func confirmHandedBack() {
        if mode == .manual, let remaining = manualRemaining {
            // 手动的期望还在、只是风扇被交还了（比如服务被关）：倒计时暂停，重新生效后接着剩余时间走
            pausedHandBackRemaining = remaining
            handBackTask?.cancel()
            handBackTask = nil
            manualUntil = nil
            handBackDeadline = nil
        }
        cancelTemperatureTimeout()
        state.released(resuming: mode != .automatic)
        confirmedPercent = nil
        setMayHoldFans(false)
        refreshThermalDemand()
        if mode == .automatic && !isQuitting && pendingHandBackReason != nil { persistConfirmedMode() }
        if let reason = pendingHandBackReason {
            pendingHandBackReason = nil
            showError(FanitoLocalization.format("%@ The fans were handed back to macOS.", reason), kind: .write)
        } else if errorKind == .handBack {
            // 之前的交还失败已经过去，撤掉提示
            clearError()
        }
        refreshLockoutNotice()
    }

    /// 退出时用：请求交还，最多等 `timeout` 秒。成功返回 nil，否则返回原因。
    private static func restore(_ client: FanHelperControlling, timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let gate = ReplyGate()
            gate.scheduleTimeout(after: timeout) {
                continuation.resume(returning: FanitoLocalization.string("The fan control service did not reply in time."))
            }
            Task {
                do {
                    try await client.restoreAutomatic()
                    gate.once { continuation.resume(returning: nil) }
                } catch let error as HelperClientError where error.receipt?.rejection == .ownedByAnotherSession {
                    // 明确由另一会话持有，本进程没有待交还的风扇。
                    gate.once { continuation.resume(returning: nil) }
                } catch {
                    Self.logControlFailure("restoreAutomaticAtQuit", error)
                    let reason = (error as? HelperClientError)?.userMessage ?? error.localizedDescription
                    gate.once { continuation.resume(returning: reason) }
                }
            }
        }
    }

    /// 硬件确认生效后才记下「上次模式」，下次启动据此恢复。
    private func persistConfirmedMode() {
        defaults.set(Self.persistedToken(for: mode), forKey: FanPreferenceKey.lastMode)
    }

    private func showError(_ message: String, kind: ErrorKind) {
        guard message != dismissedError else { return }
        dismissedError = nil
        if lastError != message { lastError = message }
        errorKind = kind
    }

    // MARK: 曲线周期评估

    /// 清掉曲线的运行状态。
    private func resetCurveState() {
        appliedPercent = nil
        confirmedPercent = nil
        cancelTemperatureTimeout()
        lastCurveStepUptime = 0
    }

    private func observeTemperature(_ stamp: SampleStamp) {
        state.observeTemperature(stamp)
        if temperatureTimeoutTask == nil { scheduleTemperatureTimeout() }
    }

    private func cancelTemperatureTimeout() {
        temperatureTimeoutTask?.cancel()
        temperatureTimeoutTask = nil
        state.resetTemperature()
    }

    /// 即使采样停止或解锁尚未完成也要交还。新读数只延后期限，不必每次重建任务。
    private func scheduleTemperatureTimeout() {
        guard let deadline = state.temperatureDeadline else { return }
        let delay = max(0, deadline - uptime)
        temperatureTimeoutTask = Task { [weak self, sleep] in
            try? await sleep(delay)
            guard !Task.isCancelled, let self else { return }
            if !checkTemperatureTimeout() { scheduleTemperatureTimeout() }
        }
    }

    private func checkTemperatureTimeout() -> Bool {
        guard let deadline = state.temperatureDeadline, uptime >= deadline else { return false }
        cancelTemperatureTimeout()
        guard !isQuitting, controlEngaged, case .preset = mode else { return false }
        giveUp(message: FanitoLocalization.string("The temperature sensor is unavailable."), lockout: false)
        return true
    }

    /// 预设（曲线）模式下每次采样调用：按 `stepInterval` 的节奏评估一次，
    /// 经滞后和步长限制得到目标，变化够大才更新目标（由对账下发）。
    private func stepCurve(for id: CoolingPresetID) {
        guard let profile = curve(for: id), let reading = observation(for: id) else {
            recomputeTargets()
            return
        }
        let elapsed = reading.stamp.capturedAt - lastCurveStepUptime
        let urgent = reading.overheating && profile.percent(at: reading.celsius) > (confirmedPercent ?? 100)
        guard elapsed >= FanCurveControlTarget.stepInterval - 0.1 || urgent, !state.operationInFlight else {
            recomputeTargets()
            return
        }
        lastCurveStepUptime = reading.stamp.capturedAt
        let target = FanCurveControlTarget.percent(
            profile: profile, temperature: reading.celsius, previous: confirmedPercent, force: false,
            elapsed: elapsed, overheating: reading.overheating
        )
        guard FanCurveControlTarget.shouldApply(
            target: target, previous: confirmedPercent, profile: profile, force: false, overheating: reading.overheating
        ) else {
            recomputeTargets()
            return
        }
        appliedPercent = target
        recomputeTargets()
    }

    private func currentTemperature(for id: CoolingPresetID) -> Double? {
        observation(for: id)?.celsius
    }

    /// 让采样器知道现在需要多频繁地读温度以及是否要读风扇控制状态：
    /// 手动模式也需要新鲜热观测续约。
    private func refreshThermalDemand() {
        var demand = FanThermalDemand.Demand()
        demand.needsLiveChipTemperature = mode != .automatic
        if case .preset(let id) = mode {
            demand.needsLiveSSDTemperature = curve(for: id)?.sensor == .ssd
        }
        demand.needsFanControlState = mode != .automatic || controlEngaged || isControlling || mayHoldFans
        FanThermalDemand.set(demand)
    }

    // MARK: 服务状态

    /// 采样时顺带复查服务状态：等待批准时每 2 秒，其余 30 秒；
    /// 每次复查只读系统里的注册状态，很便宜。
    private func pollServiceStatus() {
        let interval = serviceState == .requiresApproval
            ? Self.pendingServiceStatusInterval : Self.settledServiceStatusInterval
        guard uptime - lastServiceRefresh >= interval else { return }
        refreshServiceStatus()
    }

    /// 注册状态是已启用时，连一下服务确认它真的在跑，并核对它是不是当前这份 App 带的版本。
    private func verifyService() {
        guard !isVerifyingService else { return }
        isVerifyingService = true
        serviceState = .checking
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await lifecycle.verify()
                isVerifyingService = false
                guard let result else { refreshServiceStatus(); return }
                guard lifecycle.canWrite else { refreshServiceStatus(reverify: true); return }
                serviceState = .ready
                if result.fault != nil { latchProtection(result); return }
                if result.phase == .recoveryRequired {
                    state.transition(to: .recoveryRequired)
                    setMayHoldFans(true)
                }
                if errorKind == .service { clearError() }
                if needsInitialApply { restoreLastModeAtLaunch() }
                if mode != .automatic {
                    state.forceWrite = true
                    if safetyStamp == nil { onFreshSampleNeeded?() }
                }
                reconcile()
            } catch {
                isVerifyingService = false
                if serviceManager.runsFromTemporaryLocation {
                    serviceState = .needsApplicationsFolder
                    abandonModeAtTemporaryLocation()
                } else {
                    serviceState = .unavailable(error.localizedDescription)
                }
            }
        }
    }

    var lastHelperBuildResult: String? { lifecycle.lastHelperBuildResult }
    var lastHelperBuildQueryAt: Date? { lifecycle.lastHelperBuildQueryAt }

    static func describeBuildQuery(build: String?, failure: Error?) -> String {
        if let build { return "running build \(build)" }
        guard let failure else { return "no result" }
        guard let clientError = failure as? HelperClientError else {
            let nsError = failure as NSError
            return "failed (\(nsError.domain) \(nsError.code))"
        }
        if clientError.isTimeout { return "no response (timeout)" }
        if let code = clientError.failure?.code.rawValue { return "failed (\(code))" }
        if let underlying = clientError.underlying { return "failed (\(underlying.domain) \(underlying.code))" }
        return "failed (\(clientError.message))"
    }

    /// 不可用时的原因（不可用返回文案，可用返回 nil）。读系统里的最新注册状态。
    private func serviceProblem() -> String? {
        switch lifecycle.refresh() {
        case .enabled:
            return nil
        case .requiresApproval:
            serviceState = .requiresApproval
            return FanitoLocalization.string("The fan control service is waiting for your approval in System Settings > Login Items.")
        case .notRegistered:
            if serviceManager.runsFromTemporaryLocation {
                serviceState = .needsApplicationsFolder
                return FanitoLocalization.string("Drag Fanito to the Applications folder, then open it again.")
            }
            serviceState = .notInstalled
            return FanitoLocalization.string("The fan control service isn't installed. Install it in Settings to control the fans.")
        case .unavailable:
            return FanitoLocalization.string("The system reported an unknown service status.")
        }
    }

    /// 错误文案：前缀加上系统给的原因和错误码。
    private static func describe(_ error: Error, _ prefix: String) -> String {
        let nsError = error as NSError
        return FanitoLocalization.format(
            "%@ %@ (%@ %d)", prefix, nsError.localizedDescription, nsError.domain, nsError.code
        )
    }

    // MARK: 启动恢复、连接重置、睡眠唤醒

    /// 启动后第一次拿到风扇信息时，按「启动行为」恢复上次的模式。
    private func restoreLastModeAtLaunch() {
        if serviceState == .needsApplicationsFolder {
            abandonModeAtTemporaryLocation()
            return
        }
        // 必须先查截止时间；即使此刻所有条件齐备也不能执行过期意图。
        guard uptime < lifecycle.launchIntentDeadline else {
            needsInitialApply = false
            mode = .automatic
            state.transition(to: .released)
            recomputeTargets()
            showError(FanitoLocalization.string("The previous mode could not be restored in time."), kind: .write)
            return
        }
        guard lifecycle.canWrite, !state.releaseRequired, !fans.isEmpty, fans.count == knownFanCount,
              Set(fans.map(\.index)) == Set(0..<knownFanCount),
              fans.allSatisfy({ rpm(forFan: $0, percent: 50) != nil }), safetyStamp != nil else { return }
        if case .preset(let id) = mode {
            guard let reading = observation(for: id), uptime - reading.stamp.capturedAt <= FanControlTiming.maximumSampleAge else { return }
        } else {
            guard let frame, [frame.cpu, frame.gpu].compactMap({ $0 }).contains(where: {
                $0.stamp == frame.stamp && ($0.quality == .measured || $0.quality == .estimated)
            }) else { return }
        }
        needsInitialApply = false
        resetCurveState()
        recomputeTargets()
        state.beginRequest(.retrying)
    }

    private func connectionDidReset() {
        lifecycle.revoke()
        guard !isQuitting else { return }
        if controlEngaged && !state.releaseRequired { state.transition(to: .unknown) }
        refreshServiceStatus(reverify: true)
        guard mode != .automatic, !isPausedForSleep else { return }
        state.prepareRepair()
        explicitSelection = false
        state.forceWrite = true
        state.nextAttempt = max(state.nextAttempt, uptime + 0.5)
        scheduleReconcile(at: state.nextAttempt)
    }

    /// 服务睡前会主动交还，同一连接的本地租约也要先同步，不能直接发 apply。
    private func checkWakeSession() {
        guard mayHoldFans, lifecycle.canWrite, !state.releaseRequired else { return }
        let epoch = state.token.epoch
        let connection = helper.connectionGeneration
        checkingWakeEpoch = epoch
        Task { [weak self, helper] in
            let result: Result<ControlReceipt, Error>
            do { result = .success(try await helper.status()) }
            catch { result = .failure(error) }
            guard let self, checkingWakeEpoch == epoch else { return }
            checkingWakeEpoch = nil
            guard !isQuitting, !isPausedForSleep, !state.releaseRequired,
                  helper.connectionGeneration == connection, lifecycle.canWrite else { return }
            switch result {
            case .success(let receipt):
                if receipt.fault != nil { latchProtection(receipt); return }
                if receipt.phase == .released {
                    setMayHoldFans(false)
                } else {
                    state.transition(to: .recoveryRequired)
                }
            case .failure(let error):
                if handleTerminalError(error as? HelperClientError) { return }
                state.transition(to: .recoveryRequired)
            }
            reconcile()
        }
    }

    func handlePowerEvent(_ event: SystemPowerEvent) {
        switch event {
        case .willSleep:
            Self.log.notice("System will sleep: mode=\(Self.persistedToken(for: self.mode), privacy: .private) controlling=\(self.isControlling)")
            // 服务自己会在睡眠前交还风扇并拒绝睡眠中的写入；这边暂停对账和手动倒计时
            isPausedForSleep = true
            checkingWakeEpoch = nil
            isInDarkWake = false
            state.suspend(resuming: mode != .automatic)
            reconcileTask?.cancel()
            explicitSelection = false
            frame = nil
            resetCurveState()
            temperatureReading = nil
            if pausedHandBackRemaining == nil, let remaining = manualRemaining {
                pausedHandBackRemaining = remaining
            }
            handBackTask?.cancel()
            handBackTask = nil
            manualUntil = nil
            handBackDeadline = nil
        case .didWake(.dark):
            Self.log.notice("System wake (dark wake): staying paused")
            // 合盖后台唤醒（Power Nap 等）继续暂停，免得曲线在回去睡之前又抢走 SMC；
            // 用户亲自操作时才解除（见 resumeForUserActionInDarkWake）
            isInDarkWake = isPausedForSleep
        case .didWake(.full):
            Self.log.notice("System wake (full): paused=\(self.isPausedForSleep) mode=\(Self.persistedToken(for: self.mode), privacy: .private)")
            guard isPausedForSleep else { return }
            isPausedForSleep = false
            isInDarkWake = false
            wakeUptime = uptime
            // DarkWake 收的温度已过期，要等完全唤醒后的新读数
            temperatureReading = nil
            frame = nil
            checkWakeSession()
            onWake?()
            // 手动倒计时等醒来后的写入确认生效再接着走（见 writeSucceeded），睡眠和重新接管的时间不算
            restartLockoutRetryBackoff()
            // 唤醒后重新下发是新的恢复请求：不沿用睡前那次操作的失败上限和次数
            if mode != .automatic { state.beginRequest(.retrying) }
            state.nextAttempt = uptime + Self.wakeReapplyDelay
            scheduleReconcile(at: state.nextAttempt)
        }
    }

    // MARK: 被 SMC 拒绝后的后台重试

    /// 持续被 SMC 拒绝时，等一会儿再试原来的模式：睡眠唤醒后的拒绝常常几分钟后自己消失。
    /// 每次尝试的结果由写入成功 / 失败的回调决定，不轮询等待。
    private func startLockoutRetry(resuming resumable: Mode) {
        lockoutResumable = resumable
        lockoutReason = lastError
        lockoutStartedUptime = uptime
        lockoutAttempts = 0
        lockoutAttemptRefused = false
        lockoutSkipReason = nil
        scheduleNextLockoutAttempt()
    }

    private func scheduleNextLockoutAttempt() {
        lockoutTask?.cancel()
        guard lockoutResumable != nil else { return }
        let delay = Self.lockoutRetryDelays[min(lockoutAttempts, Self.lockoutRetryDelays.count - 1)]
        guard uptime - lockoutStartedUptime + delay <= Self.lockoutRetryWindow else {
            lockoutResumable = nil
            lockoutReason = nil
            // 只有后台尝试真被 SMC 拒绝过才建议重启；否则说真实原因
            let message = lockoutAttemptRefused
                ? FanitoLocalization.string("The SMC still refuses fan writes. Restarting your Mac clears it.")
                : FanitoLocalization.format(
                    "Fanito couldn't retry automatically: %@",
                    lockoutSkipReason ?? FanitoLocalization.string("The fan control service did not reply in time.")
                )
            showError(message, kind: .lockout)
            return
        }
        lockoutNextDelay = delay
        refreshLockoutNotice()
        lockoutTask = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            self?.runLockoutAttempt()
        }
    }

    /// 悄悄试一次原来的模式：成功就恢复，失败不弹错误、排下一次。
    private func runLockoutAttempt() {
        guard let resumable = lockoutResumable else { return }
        lockoutAttempts += 1
        // 没空（正在睡眠、有操作在途、服务没就绪、用户已经切了别的）就等下一轮
        var ready = mode == .automatic && !isPausedForSleep && !state.operationInFlight && !state.releaseRequired && serviceProblem() == nil
        if case .preset(let id) = resumable, preset(for: id) == nil || currentTemperature(for: id) == nil { ready = false }
        guard ready else {
            if isPausedForSleep {
                lockoutSkipReason = FanitoLocalization.string("The Mac was asleep.")
            } else if let problem = serviceProblem() {
                lockoutSkipReason = problem
            } else if case .preset(let id) = resumable, currentTemperature(for: id) == nil {
                lockoutSkipReason = FanitoLocalization.string("No temperature reading is available for this curve.")
            }
            scheduleNextLockoutAttempt()
            return
        }
        inLockoutAttempt = true
        mode = resumable
        state.beginRequest(.hard)
        resetCurveState()
        recomputeTargets()
        explicitSelection = false
        onFreshSampleNeeded?()
        reconcile()
    }

    /// 在提示里写明原因、是否已交还、多久后自动重试。
    private func refreshLockoutNotice() {
        guard lockoutResumable != nil, let reason = lockoutReason, !inLockoutAttempt else { return }
        var text = reason
        if !controlEngaged { text = FanitoLocalization.format("%@ The fans were handed back to macOS.", reason) }
        showError(
            text + " " + FanitoLocalization.format(
                "Fanito will retry automatically in about %d seconds.", Int(lockoutNextDelay)
            ),
            kind: .lockout
        )
    }

    private func restartLockoutRetryBackoff() {
        guard lockoutResumable != nil else { return }
        lockoutAttempts = 0
        scheduleNextLockoutAttempt()
    }

    private func cancelLockoutRetry(keepAttempt: Bool = false) {
        lockoutTask?.cancel()
        lockoutTask = nil
        if !keepAttempt {
            // 取消重试时撤掉「会自动重试」的提示
            if lockoutResumable != nil, errorKind == .lockout { clearError() }
            lockoutResumable = nil
            lockoutReason = nil
            inLockoutAttempt = false
        }
    }

    private func persistManual() {
        defaults.set(manualPercent, forKey: FanPreferenceKey.manualPercent)
        defaults.set(syncManualFans, forKey: FanPreferenceKey.syncManualFans)
        defaults.set(
            Dictionary(uniqueKeysWithValues: manualFanPercents.map { (String($0.key), $0.value) }),
            forKey: FanPreferenceKey.manualFanPercents
        )
    }

    private static func clampedPercent(_ percent: Double) -> Double {
        percent.isFinite ? min(max(percent, 0), 100) : 50
    }
}

private final class ControlActivity {
    private let token = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Fan control"
    )

    deinit { ProcessInfo.processInfo.endActivity(token) }
}
