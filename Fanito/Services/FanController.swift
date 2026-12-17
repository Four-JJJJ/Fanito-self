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
                    try await serviceManager.reRegister()
                } catch {
                    lastError = Self.describe(error, FanitoLocalization.string("Couldn't install the fan control service:"))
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
        lastServiceRefresh = ProcessInfo.processInfo.systemUptime
        switch serviceManager.refresh() {
        case .enabled:
            // 已经确认可用就不再每次都去连服务
            if reverify || serviceState != .ready { verifyService() }
        case .requiresApproval:
            serviceState = .requiresApproval
        case .notRegistered:
            serviceState = serviceManager.runsFromTemporaryLocation ? .needsApplicationsFolder : .notInstalled
        case .unavailable:
            serviceState = .unavailable(FanitoLocalization.string("The system reported an unknown service status."))
        }
    }

    // MARK: - 模式

    /// 当前模式。
    @Published private(set) var mode: Mode
    /// 硬件已确认由 Fanito 接管风扇：写入成功后为 true，确认交还 macOS 成功后才为 false。
    /// 交还进行中保持 true（同时 `isApplying` 为 true）；交还失败保持 true，原因在 `lastError`。
    /// 与 `mode`（用户请求的模式）分开：请求了不等于硬件已经执行。
    @Published private(set) var isControlling = false
    /// 硬件确认生效的模式：写入确认成功后才更新，写入失败回滚或确认交还后撤回成 `.automatic`。
    /// `mode` 是用户请求的模式，界面「运行中」和模式名应看这个。
    @Published private(set) var activeMode: Mode = .automatic
    /// 正在把模式写给硬件。
    @Published private(set) var isApplying = false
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
    func handBackBeforeQuit(isSystemShutdown: Bool, completion: @escaping (Bool) -> Void) {
        guard needsHandBackAtQuit else {
            completion(true)
            return
        }
        isQuitting = true
        // 取消退出时要恢复：手动交还按原来的截止时间接着走
        let handBackDeadlineAtQuit = handBackDeadline
        reconcileTask?.cancel()
        handBackTask?.cancel()
        lockoutTask?.cancel()
        let client = helper
        let timeout = handBackTimeout(isSystemShutdown: isSystemShutdown)
        Task { [weak self] in
            let failure = await Self.restore(client, timeout: timeout)
            guard let self else {
                completion(true)
                return
            }
            guard let failure else {
                confirmHandedBack()
                completion(true)
                return
            }
            Self.log.error("Hand-back at quit failed: \(failure, privacy: .public)")
            quitHandBackFailed = true
            // 等待期间才收到关机通知的也算关机，不弹窗
            guard !(isSystemShutdown || isSystemPoweringOff) else {
                completion(true)
                return
            }
            if confirmQuitAfterHandBackFailure(failure) {
                completion(true)
                return
            }
            // 不退了：恢复退出前停掉的计时和锁定重试，接着对账，提示留在面板里
            isQuitting = false
            quitHandBackFailed = false
            if let handBackDeadlineAtQuit {
                scheduleHandBack(remaining: max(0, handBackDeadlineAtQuit.timeIntervalSinceNow))
            }
            if lockoutResumable != nil, !inLockoutAttempt { scheduleNextLockoutAttempt() }
            showError(FanitoLocalization.format("Couldn't hand the fans back to macOS: %@", failure), kind: .handBack)
            reconcile()
            completion(false)
        }
    }

    /// 交还失败时问用户是否仍然退出，返回 true 表示「仍然退出」。测试里换成不弹窗的假实现。
    var confirmQuitAfterHandBackFailure: (String) -> Bool = { failure in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = FanitoLocalization.string("The fans couldn't be handed back to macOS")
        alert.informativeText = FanitoLocalization.format(
            "%@ After Fanito quits, the fan control service tries once more.", failure
        )
        alert.addButton(withTitle: FanitoLocalization.string("Quit Anyway"))
        alert.addButton(withTitle: FanitoLocalization.string("Cancel"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// App 终止时的兜底（没经过 `handBackBeforeQuit` 的退出）：同步交还，最多等 `quitFallbackTimeout` 秒；
    /// 等不到时 App 退出会断开连接，服务在控制者断开时自己再交还一次。
    func handBackForQuit() {
        reconcileTask?.cancel()
        handBackTask?.cancel()
        lockoutTask?.cancel()
        guard !quitHandBackFailed, needsHandBackAtQuit else { return }
        if helper.restoreAutomaticBlocking(timeout: Self.quitFallbackTimeout) {
            controlEngaged = false
            setMayHoldFans(false)
        } else {
            Self.log.error("Hand-back at quit was not confirmed in time")
        }
    }

    /// 退出时是否要交还：本次接管过，或上次留下的手动还在；服务没启用时连不上，交给服务自己。
    private var needsHandBackAtQuit: Bool {
        (controlEngaged || (mayHoldFans && fans.contains { $0.isManual == true }))
            && serviceManager.refresh() == .enabled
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
        BuiltInCoolingPreset.allCases.map { preset(for: .builtIn($0))! }
            + customPresets.map { preset(for: .custom($0.id))! }
    }

    /// 新建一个自定义预设（默认名「自定义 N」，均衡曲线），不自动切换。已有自定义预设时返回 nil。
    func createPreset() -> CoolingPresetID? {
        guard customPresets.count < CustomPresetRules.maximumCount else { return nil }
        let name = CustomPresetRules.defaultName(takenNames: presets.map(\.title))
        let created = CustomCoolingPreset(name: name, curve: BuiltInCoolingPreset.balanced.factoryCurve)
        customPresets.append(created)
        CustomCoolingPresetStore.save(customPresets, defaults: defaults)
        return .custom(created.id)
    }

    /// 删除自定义预设；内置预设不能删。正在运行时先交还 macOS。
    func deletePreset(_ id: CoolingPresetID) {
        guard case .custom(let uuid) = id, customPresets.contains(where: { $0.id == uuid }) else { return }
        if mode == .preset(id) { selectAutomatic() }
        // 针对这个预设的后台重试作废，免得删掉后又被它接管
        if lockoutResumable == .preset(id) { cancelLockoutRetry() }
        customPresets.removeAll { $0.id == uuid }
        CustomCoolingPresetStore.save(customPresets, defaults: defaults)
    }

    /// 重命名自定义预设。成功返回 nil，否则返回名字的问题（`message` 可直接显示）。
    @discardableResult
    func renamePreset(_ id: CoolingPresetID, to name: String) -> CustomPresetRules.NameProblem? {
        guard case .custom(let uuid) = id,
              let index = customPresets.firstIndex(where: { $0.id == uuid }) else { return .empty }
        let taken = CustomPresetRules.reservedNames + customPresets.filter { $0.id != uuid }.map(\.name)
        if let problem = CustomPresetRules.problem(with: name, takenNames: taken) { return problem }
        customPresets[index].name = CustomPresetRules.normalized(name)
        CustomCoolingPresetStore.save(customPresets, defaults: defaults)
        return nil
    }

    /// 某个预设当前的曲线；预设不存在时返回均衡出厂曲线。
    func curve(for id: CoolingPresetID) -> FanCurveProfile {
        switch id {
        case .builtIn(let preset):
            builtInCurves[preset] ?? preset.factoryCurve
        case .custom(let uuid):
            customPresets.first { $0.id == uuid }?.curve ?? BuiltInCoolingPreset.balanced.factoryCurve
        }
    }

    /// 保存曲线（自动整理合法）。正在运行的预设会立即重新下发。
    func updateCurve(_ curve: FanCurveProfile, for id: CoolingPresetID) {
        let cleaned = curve.sanitized()
        guard cleaned != self.curve(for: id) else { return }
        switch id {
        case .builtIn(let preset):
            builtInCurves[preset] = cleaned
            persistBuiltInCurves()
        case .custom(let uuid):
            guard let index = customPresets.firstIndex(where: { $0.id == uuid }) else { return }
            customPresets[index].curve = cleaned
            CustomCoolingPresetStore.save(customPresets, defaults: defaults)
        }
        // 正在运行的预设按新曲线直接取当前温度的值，不走日常调速的滞后和步长限制
        if mode == .preset(id) { appliedPercent = nil }
        recomputeTargets()
        if mode == .preset(id) { userChangedTargets() }
    }

    /// 恢复出厂曲线；自定义预设恢复成新建时的均衡曲线。
    func resetToFactory(_ id: CoolingPresetID) {
        let factory = id.builtInPreset?.factoryCurve ?? BuiltInCoolingPreset.balanced.factoryCurve
        updateCurve(factory, for: id)
    }

    /// 曲线是否已经是出厂形状。
    func hasFactoryCurve(_ id: CoolingPresetID) -> Bool {
        let factory = id.builtInPreset?.factoryCurve ?? BuiltInCoolingPreset.balanced.factoryCurve
        return curve(for: id).hasSameShape(as: factory)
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
        let profile = curve(for: id)
        guard let reading = temperatureReading,
              let celsius = profile.sensor.temperature(in: reading) else { return nil }
        return (celsius, profile.percent(at: celsius))
    }

    /// 由 App 每次采样后调用：更新风扇和温度（实际状态），重新计算目标转速，再对账。
    func update(with snapshot: SystemSnapshot) {
        guard snapshot.sampledAt >= wakeUptime else { return }
        if isPausedForSleep {
            // DarkWake 里只收读数不对账：用户这时再操作，才有风扇和温度可用
            if isInDarkWake { storeReadings(from: snapshot) }
            return
        }
        storeReadings(from: snapshot)
        helper.setExpectedFanCount(knownFanCount)
        pollServiceStatus()
        if needsInitialApply { restoreLastModeAtLaunch() }
        // 服务没就绪时预设还没生效，不跑曲线评估，也就不会因为暂时缺温度把等着的选择放弃掉
        if case .preset(let id) = mode, !needsInitialApply, serviceState == .ready {
            let sensor = curve(for: id).sensor
            let sampled = sensor == .ssd ? snapshot.didSampleSSD : snapshot.didSampleChip
            if controlEngaged, sampled, temperatureReading.flatMap({ sensor.temperature(in: $0) }) != nil {
                renewTemperatureTimeout()
            }
            if checkTemperatureTimeout() { return }
            stepCurve(for: id)
        } else {
            // 曲线没在评估（等服务、睡眠中、启动恢复前）：目标跟着当前温度走，不留旧值当下次下发的基准
            if case .preset = mode { appliedPercent = nil }
            recomputeTargets()
        }
        reconcile(targetsUpdated: true)
    }

    /// 记下这次采样的风扇和温度（实际状态）。
    private func storeReadings(from snapshot: SystemSnapshot) {
        fans = snapshot.power.fans
        // 以 SMC 报告的风扇数为准：某只风扇转速没读到时采样会少一只，不能拿残缺的列表下发
        knownFanCount = max(knownFanCount, snapshot.power.reportedFanCount, fans.count)
        forceTestSet = snapshot.power.fanForceTestSet
        if forceTestSet != nil { hasForceTest = true }
        var reading = FanTemperatureReading(snapshot: snapshot)
        if !snapshot.didSampleChip {
            reading.cpuCelsius = temperatureReading?.cpuCelsius
            reading.gpuCelsius = temperatureReading?.gpuCelsius
            reading.batteryCelsius = temperatureReading?.batteryCelsius
        }
        if !snapshot.didSampleSSD { reading.ssdCelsius = temperatureReading?.ssdCelsius }
        temperatureReading = reading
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

    private var builtInCurves: [BuiltInCoolingPreset: FanCurveProfile]
    @Published private(set) var customPresets: [CustomCoolingPreset]
    private var handBackTask: Task<Void, Never>?

    // 后端运行状态
    private let helper: FanHelperControlling
    private let serviceManager: FanServiceControlling
    /// 偏好存储；测试传入临时的，不碰用户真实的设置。
    private let defaults: UserDefaults
    private var powerObserver: SystemPowerObserver?
    private var observers: [NSObjectProtocol] = []
    private var isPausedForSleep = false
    /// 暂停期间系统已 DarkWake（比如无显示器的 Mac 被远程唤醒）：这时用户亲自操作才解除暂停。
    private var isInDarkWake = false
    var onWake: (() -> Void)?
    private var wakeUptime: TimeInterval = 0
    /// 手动倒计时暂停时剩下的秒数（睡眠中，或风扇被交还而手动期望还在）；手动重新确认生效时接着走。
    private var pausedHandBackRemaining: TimeInterval?
    /// 退出流程已接手交还，对账不再发起操作。
    private var isQuitting = false
    /// 退出前的交还失败了、用户选了仍然退出：终止时不再阻塞重试一次。
    private var quitHandBackFailed = false

    // 实际状态
    /// 在途的写入、交还，各最多一笔。写入在途时只有交还能插队（服务会中止解锁、回滚后再交还）。
    private var writeInFlight = false
    private var restoreInFlight = false
    private var operationInFlight: Bool { writeInFlight || restoreInFlight }
    /// 上次成功写入的每个风扇的目标转速（取整），用来跳过重复写入。
    private var lastSentTargets: [Int: Int]?
    /// 本次运行里是否接管过风扇、还没确认交还。写入开始时就置位：结果没回来前也要当作可能已接管。
    private var controlEngaged = false
    /// 最近一次写入成功的时间；之后的采样要过一段宽限期才拿来对账。
    private var lastWriteSuccessUptime: TimeInterval = 0
    /// 这台 Mac 的风扇数（SMC 报告的和读到过的取大）；某次采样少了风扇（转速没读到）时不拿它下发。
    private var knownFanCount = 0
    /// 采样从什么时候开始一直读不全（缺风扇、缺转速范围、缺温度）；接管前一直读不全才提示。
    private var incompleteReadingSince: TimeInterval?
    /// 最近一次采样里 Ftst 是否置位；本次运行里读到过 Ftst 的 Mac，读不到时不当作已清零。
    private var forceTestSet: Bool?
    private var hasForceTest = false

    // 对账
    /// 下一次写入是否必须发（切换模式、改设置、唤醒、连接重置、失败重试），即使目标没变。
    private var forceWrite = false
    /// 当前请求的失败处理方式；写入成功后回到 `.soft`。
    private var policy: WritePolicy = .soft
    /// 当前请求连续失败的次数；只有成功才清零，超时、连接重置都不清。
    private var failures = 0
    /// 交还连续失败的次数。
    private var restoreFailures = 0
    /// 失败后的退避：到这个时间前不发起新的操作。
    private var nextAttemptUptime: TimeInterval = 0
    private var reconcileTask: Task<Void, Never>?
    /// 接管后被 macOS 收回、重新接管的连续次数。
    private var driftRepairs = 0

    // 曲线
    /// 预设模式经滞后和步长限制后的实际输出百分比。
    private var appliedPercent: Double?
    /// 硬件确认过的预设输出百分比；曲线的滞后、步长和「是否重写」都以它为准，失败后清空。
    /// 设置里的曲线编辑器用它画「现在」的实际转速。
    private(set) var confirmedPercent: Double?
    private var lastCurveStepUptime: TimeInterval = 0
    private var temperatureDeadline: TimeInterval?
    private var temperatureTimeoutTask: Task<Void, Never>?

    // 服务、启动
    private var needsInitialApply = false
    /// 启动恢复等依赖（服务、风扇读数、温度）的截止时间。
    private var launchRestoreDeadline: TimeInterval = 0
    private var lastServiceRefresh: TimeInterval = 0
    private var isVerifyingService = false
    private var serviceMigrationAttempted = false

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

    /// 每次用户请求（切换模式、放弃接管）加一；写入的回复带着发起时的代际，旧回复不能改写新状态。
    private var requestGeneration = 0
    /// 每次睡眠加一；睡眠前发出的写入，回复在睡眠后到达时作废。
    private var sleepEpoch = 0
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

        var curves: [BuiltInCoolingPreset: FanCurveProfile] = [:]
        if let data = defaults.data(forKey: FanPreferenceKey.builtInCurves),
           let decoded = try? JSONDecoder().decode([String: FanCurveProfile].self, from: data) {
            for (raw, profile) in decoded {
                if let preset = BuiltInCoolingPreset(rawValue: raw) { curves[preset] = profile.sanitized() }
            }
        }
        builtInCurves = curves

        let custom = CustomCoolingPresetStore.load(defaults: defaults)
        customPresets = custom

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
        launchRestoreDeadline = clock() + Self.launchRestoreTimeout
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
        return FanPreset(id: id, title: title, curve: curve(for: id), isRunning: activeMode == .preset(id))
    }

    /// 临时位置跑不了服务（服务卡片已说明）：放弃跑不起来的模式，回到自动，不覆盖保存的上次模式，也不弹错误卡片。
    /// 已经接管过风扇时不动，交给正常的交还流程。
    private func abandonModeAtTemporaryLocation() {
        guard !controlEngaged else { return }
        needsInitialApply = false
        guard mode != .automatic else { return }
        mode = .automatic
        handBackTask?.cancel()
        handBackDeadline = nil
        recomputeTargets()
    }

    /// 用户选了一个模式：记成新的期望，交给对账去执行。
    private func setMode(_ newMode: Mode) {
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
            } else if case .preset(let id) = newMode, currentTemperature(for: id) == nil {
                // 接管前确认曲线有温度可用，不满足就不切换，也就不用回滚
                showError(FanitoLocalization.string("No temperature reading is available for this curve."), kind: .write)
                return
            }
        }
        mode = newMode
        requestGeneration += 1
        pendingHandBackReason = nil
        beginRequest(.hard)
        restoreFailures = 0
        // 明确选了自动就马上记下，下次启动不再接管；其余模式要等硬件确认后才记（见 persistConfirmedMode）
        if newMode == .automatic { persistConfirmedMode() }
        scheduleHandBack()
        resetCurveState()
        recomputeTargets()
        reconcile()
    }

    /// 手动转速、同步开关、曲线被用户改了：马上按新目标写一次，失败就交还。
    /// 换一代请求：还在途的旧目标写入失败时不算在新目标头上。
    private func userChangedTargets() {
        resumeForUserActionInDarkWake()
        requestGeneration += 1
        beginRequest(.hard)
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
        onWake?()
    }

    /// 开始一个新请求：按它的失败处理方式重新计数，立即可以发。
    private func beginRequest(_ newPolicy: WritePolicy) {
        policy = newPolicy
        failures = 0
        nextAttemptUptime = 0
        forceWrite = true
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
            handBackDeadline = nil
            return
        }
        let seconds = remaining ?? total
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
            let profile = curve(for: id)
            if let reading = temperatureReading, let celsius = profile.sensor.temperature(in: reading) {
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
        guard let minimum = fan.minimumRPM, let maximum = fan.maximumRPM else { return nil }
        return FanRPMScale.rpm(forPercent: percent, minimumRPM: minimum, maximumRPM: maximum)
    }

    // MARK: - 后端：对账、下发、交还、睡眠唤醒

    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "fan-control")

    /// 控制服务的结构化失败写进日志：英文操作名 + 错误码字段，诊断时不用靠本地化文案判断。
    private static func logControlFailure(_ operation: String, _ error: Error) {
        guard let clientError = error as? HelperClientError else {
            let nsError = error as NSError
            log.error("Fan control failed: operation=\(operation, privacy: .public) domain=\(nsError.domain, privacy: .public) code=\(nsError.code)")
            return
        }
        if let failure = clientError.failure {
            log.error("""
                Fan control failed: operation=\(operation, privacy: .public) code=\(failure.code.rawValue, privacy: .public) \
                smcKey=\(failure.smcKey ?? "-", privacy: .public) resultCode=\(failure.resultCode.map { String($0) } ?? "-", privacy: .public) \
                fanIndex=\(failure.fanIndex.map { String($0) } ?? "-", privacy: .public) durationMS=\(failure.durationMS.map { String($0) } ?? "-", privacy: .public) \
                message=\(failure.message, privacy: .public)
                """)
        } else {
            let underlying = clientError.underlying
            log.error("""
                Fan control failed: operation=\(operation, privacy: .public) connectionFailure=\(clientError.isConnectionFailure) \
                timeout=\(clientError.isTimeout) domain=\(underlying?.domain ?? "-", privacy: .public) \
                code=\(underlying.map { String($0.code) } ?? "-", privacy: .public) message=\(clientError.message, privacy: .public)
                """)
        }
    }

    /// 写入失败时怎么处理：连续失败到上限就放弃接管、交还 macOS。
    private enum WritePolicy {
        /// 用户刚做的操作：失败一次就交还并报错。
        case hard
        /// 预设按曲线的周期写入。
        case soft
        /// 重新下发（唤醒、连接重置、启动恢复、被 macOS 收回后重新接管）。
        case retrying

        var failureLimit: Int {
            switch self {
            case .hard: 1
            case .soft: 5
            case .retrying: 3
            }
        }
    }

    /// 提示的来源。
    private enum ErrorKind {
        case write
        case handBack
        case service
        case lockout
    }

    private static let temperatureTimeout: TimeInterval = 30
    /// 启动时等服务和读数就绪的最长时间（秒）。
    private static let launchRestoreTimeout: TimeInterval = 30
    /// 唤醒后等这么久再重新下发：SMC 刚醒来时回答很慢。
    private static let wakeReapplyDelay: TimeInterval = 2
    /// 写入失败后隔多久再试。
    private static let writeRetryDelay: TimeInterval = 2
    /// 交还失败后每隔多久重试，最多几次。
    private static let restoreRetryInterval: TimeInterval = 5
    private static let restoreRetryLimit = 5
    /// 写入成功后过这么久，采样读到的模式键才拿来对账（采样本身可能比写入早一拍）。
    private static let driftGrace: TimeInterval = 5
    /// 被 macOS 收回后连续重新接管几次仍被收回，就放弃。
    private static let driftRepairLimit = 3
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
        powerObserver = SystemPowerObserver(name: FanitoService.appBundleID) { [weak self] event in
            // 回调在主 run loop 上，直接进入主线程隔离
            MainActor.assumeIsolated { self?.handlePowerEvent(event) }
        }
        powerObserver?.start()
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
                      ProcessInfo.processInfo.systemUptime - self.lastServiceRefresh >= Self.pendingServiceStatusInterval
                else { return }
                self.refreshServiceStatus()
            }
        })
    }

    // MARK: 对账

    /// 比较期望和实际，需要时发起一次写入或交还。
    private func reconcile(targetsUpdated: Bool = false) {
        guard !isPausedForSleep, !needsInitialApply, !isQuitting, !restoreInFlight else { return }
        // 写入在途（多半在等 Ftst 解锁）时只有「交还」能插队：用户点了自动就马上发，不用等解锁做完
        guard !writeInFlight || mode == .automatic else { return }
        let now = uptime
        guard now >= nextAttemptUptime else {
            scheduleReconcile(at: nextAttemptUptime)
            return
        }
        if mode == .automatic {
            reconcileAutomatic()
        } else {
            if !targetsUpdated { recomputeTargets() }
            reconcileControl(now: now)
        }
    }

    /// 期望是交还 macOS：本次接管过、或上次运行留下的手动还在，就请求交还。
    private func reconcileAutomatic() {
        let observedManual = fans.contains { $0.isManual == true }
        // 只处理 Fanito 自己留下的手动，别的软件在控制风扇时不去抢
        if !controlEngaged, !(mayHoldFans && observedManual) {
            // 读全了所有风扇、都不在手动，才能确定上次留下的手动已经不在了
            let leftoverPossible = mayHoldFans && !sampleConfirmsReleased
            // 放弃时其实还没写过硬件：直接把「已交还」的结果告诉用户；
            // 上次残留的交还失败过、现在采样确认已交还：撤掉「仍由 Fanito 控制」和失败提示
            if pendingHandBackReason != nil || (isControlling && sampleConfirmsReleased) { confirmHandedBack() }
            setMayHoldFans(leftoverPossible)
            return
        }
        // 上次运行留下的手动还在：风扇确实在 Fanito 手里，交还确认前界面不能说 macOS 在调节
        if mayHoldFans, observedManual { isControlling = true }
        // 服务被停用（比如在系统设置里关掉）：服务退出前会自己交还，按读到的模式键确认
        guard serviceManager.refresh() == .enabled else {
            if sampleConfirmsReleased {
                confirmHandedBack()
            } else if controlEngaged, observedManual {
                showError(
                    FanitoLocalization.string("The fan control service is off, but the fans are still in manual mode."),
                    kind: .handBack
                )
            }
            return
        }
        // 交还重试用完就不再发请求（用户再选「自动」或服务重新就绪时重新开始），但采样确认已交还时照样确认
        guard restoreFailures < Self.restoreRetryLimit else {
            if sampleConfirmsReleased { confirmHandedBack() }
            return
        }
        startRestore()
    }

    /// 期望是接管：没接管、目标变了、要求强制写、或采样读到风扇被 macOS 收回，就下发一次。
    private func reconcileControl(now: TimeInterval) {
        // 服务没确认可用（检查中、正在换新版、连不上）：期望保持不变，等确认为可用再下发；
        // 连不上的原因和重新安装入口在服务提示里
        if serviceState != .ready {
            let problem = serviceProblem() ?? ""
            if serviceState == .notInstalled || serviceState == .requiresApproval {
                // 等服务就绪，期望保持不变。服务被关掉时它退出前会交还：读到风扇都回到 macOS 手里就撤掉「运行中」
                if controlEngaged, sampleConfirmsReleased { confirmHandedBack() }
                showError(
                    problem + " " + FanitoLocalization.string("Your choice will start automatically once the service is ready."),
                    kind: .service
                )
                return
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
            if now - since >= Self.incompleteReadingNoticeDelay { forceWrite = true }
        }
        let rounded = targets.mapValues { Int($0.rounded()) }
        let drift = observedDrift(now: now)
        guard forceWrite || !controlEngaged || rounded != lastSentTargets || drift else {
            // 硬件已经是这个转速，曲线的基准跟着更新
            if case .preset = mode { confirmedPercent = appliedPercent }
            return
        }
        if drift {
            driftRepairs += 1
            Self.log.error("The fans left manual mode after a confirmed write; taking them over again (\(self.driftRepairs))")
            guard driftRepairs <= Self.driftRepairLimit else {
                giveUp(message: FanitoLocalization.string("macOS keeps taking the fans back from Fanito."), lockout: false)
                return
            }
            if policy == .soft { policy = .retrying }
        }
        startWrite(targets, rounded: rounded)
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

    /// 写入确认成功一段时间后，采样读到的模式键说某个风扇不在手动：被 macOS 收回了。
    /// 都还在手动时清掉连续重新接管的计数。
    private func observedDrift(now: TimeInterval) -> Bool {
        guard controlEngaged, lastSentTargets != nil, now - lastWriteSuccessUptime >= Self.driftGrace,
              !fans.isEmpty else { return false }
        let released = fans.contains { $0.isManual == false }
        if !released { driftRepairs = 0 }
        return released
    }

    /// 最近一次采样读全了所有风扇、每只的模式键都说不在手动，且 Ftst 已清零：确认风扇已在 macOS 手里，
    /// 和控制服务确认交还的条件一样。少一只风扇、模式键或 Ftst 没读到都不算，免得把没交还的当成已交还。
    private var sampleConfirmsReleased: Bool {
        !fans.isEmpty && fans.count >= knownFanCount && fans.allSatisfy { $0.isManual == false }
            && (hasForceTest ? forceTestSet == false : true)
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

    private struct RequestToken {
        let generation: Int
        let epoch: Int
    }

    private var currentToken: RequestToken { RequestToken(generation: requestGeneration, epoch: sleepEpoch) }

    // MARK: 写入

    private func startWrite(_ targets: [Int: Float], rounded: [Int: Int]) {
        let token = currentToken
        var sentPercent: Double?
        if case .preset = mode { sentPercent = appliedPercent }
        writeInFlight = true
        isApplying = true
        forceWrite = false
        // 先记下「可能占着风扇」，写到一半 App 被结束时下次启动也知道要交还
        controlEngaged = true
        if case .preset = mode, temperatureDeadline == nil { renewTemperatureTimeout() }
        setMayHoldFans(true)
        refreshThermalDemand()
        let client = helper
        Task { [weak self] in
            do {
                try await client.setFanTargets(targets)
                self?.writeSucceeded(rounded, percent: sentPercent, token: token)
            } catch {
                Self.logControlFailure("setFanTargets", error)
                let clientError = error as? HelperClientError
                self?.writeFailed(
                    message: clientError?.userMessage ?? error.localizedDescription,
                    lockout: clientError?.indicatesSMCWriteLockout ?? false,
                    sleeping: clientError?.isSystemSleeping ?? false,
                    token: token
                )
            }
        }
    }

    private func writeSucceeded(_ rounded: [Int: Int], percent: Double?, token: RequestToken) {
        writeInFlight = false
        isApplying = operationInFlight
        // 插队的交还已经确认：服务按顺序先做完这次写入才交还，硬件已在 macOS 手里，这次结果作废
        guard controlEngaged else {
            reconcile()
            return
        }
        // 睡眠前发出的写入：服务在睡眠前已交还，这次成功不代表现在的状态
        guard token.epoch == sleepEpoch else {
            reconcile()
            return
        }
        isControlling = true
        lastWriteSuccessUptime = uptime
        // 写入期间用户已经换了请求：硬件确实被接管了，但这次结果不记，接着对账下发新的期望
        guard token.generation == requestGeneration else {
            reconcile()
            return
        }
        if mode != .automatic {
            lastSentTargets = rounded
            confirmedPercent = percent
            activeMode = mode
            persistConfirmedMode()
            // 手动确认生效：第一次从这时开始算保持时长，暂停过的接着剩余时间走
            if mode == .manual, handBackTask == nil {
                let remaining = pausedHandBackRemaining
                pausedHandBackRemaining = nil
                scheduleHandBack(remaining: remaining)
            }
        }
        failures = 0
        policy = .soft
        clearError()
        if inLockoutAttempt {
            // 后台重试成功：恢复原来的模式，手动计时重新开始
            inLockoutAttempt = false
            lockoutTask?.cancel()
            lockoutResumable = nil
            lockoutReason = nil
            scheduleHandBack()
        }
        reconcile()
    }

    private func writeFailed(message: String, lockout: Bool, sleeping: Bool, token: RequestToken) {
        writeInFlight = false
        isApplying = operationInFlight
        // 写入失败时服务会把所有风扇交还 macOS（回滚没成功时下面的交还会再确认），之前写入的目标都不再有效
        lastSentTargets = nil
        confirmedPercent = nil
        appliedPercent = nil
        activeMode = .automatic
        forceWrite = true
        // 旧请求或睡眠前的失败不计数，接着按新的期望对账（被插队的交还中止的写入也走这里）
        guard token.epoch == sleepEpoch, token.generation == requestGeneration else {
            Self.log.notice("Ignored a stale failed write: \(message, privacy: .public)")
            reconcile()
            return
        }
        if sleeping {
            // Mac 正在睡眠，风扇在 macOS 手里；醒来后会重新下发，不算失败也不报错
            Self.log.notice("Write refused: the Mac is going to sleep")
            return
        }
        Self.log.error("Fan write failed: \(message, privacy: .public)")
        failures += 1
        if failures >= policy.failureLimit {
            giveUp(message: message, lockout: lockout)
            return
        }
        showError(message, kind: .write)
        nextAttemptUptime = uptime + Self.writeRetryDelay
        scheduleReconcile(at: nextAttemptUptime)
    }

    /// 放弃接管：期望改回自动、显示原因，对账会请求交还；确认交还后才告诉用户「已交还」。
    /// 被 SMC 拒绝（解锁一直不成功等）时，在后台按退避间隔自动重试原来的模式。
    private func giveUp(message: String, lockout: Bool) {
        let resumable = mode
        Self.log.error("Giving up fan control: mode=\(Self.persistedToken(for: resumable), privacy: .public) lockout=\(lockout) failures=\(self.failures) driftRepairs=\(self.driftRepairs)")
        // 后台重试里的失败由重试自己接着排下一次，不能取消它
        if !inLockoutAttempt { cancelLockoutRetry(keepAttempt: true) }
        mode = .automatic
        requestGeneration += 1
        handBackTask?.cancel()
        handBackTask = nil
        handBackDeadline = nil
        lastSentTargets = nil
        resetCurveState()
        recomputeTargets()
        beginRequest(.hard)
        restoreFailures = 0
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
        let token = currentToken
        restoreInFlight = true
        isApplying = true
        let client = helper
        Task { [weak self] in
            do {
                try await client.restoreAutomatic()
                self?.restoreSucceeded()
            } catch {
                Self.logControlFailure("restoreAutomatic", error)
                self?.restoreFailed((error as? HelperClientError)?.userMessage ?? error.localizedDescription, token: token)
            }
        }
    }

    private func restoreSucceeded() {
        restoreInFlight = false
        isApplying = operationInFlight
        restoreFailures = 0
        confirmHandedBack()
        reconcile()
    }

    private func restoreFailed(_ reason: String, token: RequestToken) {
        restoreInFlight = false
        isApplying = operationInFlight
        // 交还期间用户已经换了模式：旧请求的失败不提示也不退避，按新的期望对账
        guard token.generation == requestGeneration else {
            Self.log.notice("Ignored a stale failed hand-back: \(reason, privacy: .public)")
            reconcile()
            return
        }
        // 交还没确认：按仍在 Fanito 手里显示（首次接管途中就点了自动时也一样），不说「已交还」
        if controlEngaged || mayHoldFans { isControlling = true }
        pendingHandBackReason = nil
        showError(FanitoLocalization.format("Couldn't hand the fans back to macOS: %@", reason), kind: .handBack)
        restoreFailures += 1
        // 每隔几秒再请求一次；次数用完就停，用户再选「自动」会重新开始
        guard restoreFailures < Self.restoreRetryLimit else { return }
        nextAttemptUptime = uptime + Self.restoreRetryInterval
        scheduleReconcile(at: nextAttemptUptime)
    }

    /// 硬件确认已经在 macOS 手里：更新状态，并把放弃接管的结果告诉用户。
    private func confirmHandedBack() {
        if mode == .manual, let deadline = handBackDeadline {
            // 手动的期望还在、只是风扇被交还了（比如服务被关）：倒计时暂停，重新生效后接着剩余时间走
            pausedHandBackRemaining = max(0, deadline.timeIntervalSinceNow)
            handBackTask?.cancel()
            handBackTask = nil
            handBackDeadline = nil
        }
        restoreFailures = 0
        cancelTemperatureTimeout()
        controlEngaged = false
        isControlling = false
        activeMode = .automatic
        lastSentTargets = nil
        confirmedPercent = nil
        setMayHoldFans(false)
        refreshThermalDemand()
        if mode == .automatic { persistConfirmedMode() }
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

    private func renewTemperatureTimeout() {
        temperatureDeadline = uptime + Self.temperatureTimeout
        if temperatureTimeoutTask == nil { scheduleTemperatureTimeout() }
    }

    private func cancelTemperatureTimeout() {
        temperatureTimeoutTask?.cancel()
        temperatureTimeoutTask = nil
        temperatureDeadline = nil
    }

    /// 即使采样停止或解锁尚未完成也要交还。新读数只延后期限，不必每次重建任务。
    private func scheduleTemperatureTimeout() {
        guard let deadline = temperatureDeadline else { return }
        let delay = max(0, deadline - uptime)
        temperatureTimeoutTask = Task { [weak self, sleep] in
            try? await sleep(delay)
            guard !Task.isCancelled, let self else { return }
            if !checkTemperatureTimeout() { scheduleTemperatureTimeout() }
        }
    }

    private func checkTemperatureTimeout() -> Bool {
        guard let deadline = temperatureDeadline, uptime >= deadline else { return false }
        cancelTemperatureTimeout()
        guard !isQuitting, controlEngaged, case .preset = mode else { return false }
        giveUp(message: FanitoLocalization.string("The temperature sensor is unavailable."), lockout: false)
        return true
    }

    /// 预设（曲线）模式下每次采样调用：按 `stepInterval` 的节奏评估一次，
    /// 经滞后和步长限制得到目标，变化够大才更新目标（由对账下发）。
    private func stepCurve(for id: CoolingPresetID) {
        let now = uptime
        // 采样可能比评估更密（面板打开时 0.5 秒），只按评估节奏走
        guard now - lastCurveStepUptime >= FanCurveControlTarget.stepInterval - 0.1, !operationInFlight else {
            recomputeTargets()
            return
        }
        lastCurveStepUptime = now
        let profile = curve(for: id)
        guard let celsius = currentTemperature(for: id) else {
            recomputeTargets()
            return
        }
        let target = FanCurveControlTarget.percent(
            profile: profile, temperature: celsius, previous: confirmedPercent, force: false
        )
        guard FanCurveControlTarget.shouldApply(
            target: target, previous: confirmedPercent, profile: profile, force: false
        ) else {
            recomputeTargets()
            return
        }
        appliedPercent = target
        recomputeTargets()
    }

    private func currentTemperature(for id: CoolingPresetID) -> Double? {
        guard let reading = temperatureReading else { return nil }
        return curve(for: id).sensor.temperature(in: reading)
    }

    /// 让采样器知道现在需要多频繁地读温度以及是否要读风扇控制状态：
    /// 只有预设在跑时才加快温度；只有接管中或可能残留手动状态时才每次读 Ftst 和 F%dmd。
    private func refreshThermalDemand() {
        var demand = FanThermalDemand.Demand()
        if case .preset(let id) = mode {
            demand.needsLiveChipTemperature = true
            demand.needsLiveSSDTemperature = curve(for: id).sensor == .ssd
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
        guard ProcessInfo.processInfo.systemUptime - lastServiceRefresh >= interval else { return }
        refreshServiceStatus()
    }

    /// 注册状态是已启用时，连一下服务确认它真的在跑，并核对它是不是当前这份 App 带的版本。
    private func verifyService() {
        guard !isVerifyingService else { return }
        isVerifyingService = true
        // 已可用时复查不改状态，界面不闪「检查中」；连不上再变成不可用
        if serviceState != .ready { serviceState = .checking }
        let client = helper
        Task { [weak self] in
            var build: String?
            var failure: Error?
            do {
                build = try await client.runningBuild()
            } catch {
                failure = error
            }
            self?.finishVerifying(build: build, failure: failure)
        }
    }

    private func finishVerifying(build: String?, failure: Error?) {
        isVerifyingService = false
        lastHelperBuildResult = Self.describeBuildQuery(build: build, failure: failure)
        lastHelperBuildQueryAt = Date()
        Self.log.notice("Helper build query: \(self.lastHelperBuildResult ?? "-", privacy: .public) expected=\(FanServiceManager.currentBuild, privacy: .public)")
        // 覆盖更新后旧服务可能在回复版本前拒绝连接。只对这种中断和正常回复检查迁移。
        let underlying = (failure as? HelperClientError)?.underlying
        let interrupted = underlying?.domain == NSCocoaErrorDomain && underlying?.code == NSXPCConnectionInterrupted
        let isTemporaryLocation = serviceManager.runsFromTemporaryLocation
        if !serviceMigrationAttempted, !isTemporaryLocation, failure == nil || interrupted,
           serviceManager.needsReRegistration(runningBuild: build) {
            serviceMigrationAttempted = true
            serviceState = .checking
            isVerifyingService = true
            Task { [weak self] in
                guard let self else { return }
                var failure: String?
                // 查询版本期间用户可能已在系统设置里停用服务。
                if serviceManager.refresh() == .enabled {
                    do {
                        try await serviceManager.reRegister()
                    } catch {
                        failure = Self.describe(error, FanitoLocalization.string("Couldn't update the fan control service:"))
                    }
                }
                isVerifyingService = false
                if let failure {
                    serviceState = .unavailable(failure)
                    return
                }
                refreshServiceStatus()
            }
            return
        }
        if let failure {
            // 临时位置不能重装，换成「先拖进应用程序」的提示
            serviceState = isTemporaryLocation ? .needsApplicationsFolder : .unavailable(failure.localizedDescription)
            if isTemporaryLocation { abandonModeAtTemporaryLocation() }
            return
        }
        // 临时位置不能重装服务：已启用的服务构建号和本 App 不一致时不能当作可用。
        // 只比构建号：已存路径必然是「应用程序」里那份，路径不同不代表服务用不了
        if isTemporaryLocation, let build, build != "unknown", build != FanServiceManager.currentBuild {
            serviceState = .needsApplicationsFolder
            // 版本查询可能比首帧采样晚回来，启动恢复已经结束，这里也要放弃
            abandonModeAtTemporaryLocation()
            return
        }
        if !isTemporaryLocation { serviceManager.markCurrentBundleRegistered() }
        let becameReady = serviceState != .ready
        serviceState = .ready
        // 服务刚变得可用：等着它的期望（之前选的模式、启动恢复）现在执行
        if errorKind == .service { clearError() }
        if mode != .automatic { forceWrite = true }
        // 之前交还用完了重试次数：服务从不可用变成可用后重新开始。已可用时的复查只说明服务能回话，不重开
        if becameReady { restoreFailures = 0 }
        reconcile()
    }

    /// 最近一次查询运行中服务构建号的结果（构建号 / 无回应 / 失败码），只供诊断报告读取。
    private(set) var lastHelperBuildResult: String?
    private(set) var lastHelperBuildQueryAt: Date?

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
        switch serviceManager.refresh() {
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
        // 服务没装或等批准：期望保持上次的模式，服务一就绪就由对账恢复
        if let problem = serviceProblem(), serviceState == .notInstalled || serviceState == .requiresApproval {
            needsInitialApply = false
            showError(
                problem + " " + FanitoLocalization.string("Your choice will start automatically once the service is ready."),
                kind: .service
            )
            return
        }
        if serviceState == .needsApplicationsFolder {
            abandonModeAtTemporaryLocation()
            return
        }
        // 其余依赖没就绪就继续等（风扇和温度读数到达、服务连上），不碰保存的模式
        var waiting: String?
        if fans.isEmpty {
            waiting = FanitoLocalization.string("No fan with a known speed range was found.")
        } else if let problem = serviceProblem() {
            waiting = problem
        } else if case .preset(let id) = mode, currentTemperature(for: id) == nil {
            waiting = FanitoLocalization.string("No temperature reading is available for this curve.")
        }
        if let waiting {
            guard uptime >= launchRestoreDeadline else { return }
            // 等到超时放弃：这次先留在自动，保存的上次模式不覆盖
            needsInitialApply = false
            mode = .automatic
            handBackTask?.cancel()
            handBackDeadline = nil
            recomputeTargets()
            showError(waiting, kind: .write)
            return
        }
        needsInitialApply = false
        resetCurveState()
        recomputeTargets()
        beginRequest(.retrying)
    }

    /// 服务连接被拆掉（回复超时或服务进程中断）：服务重启后不记得任何模式，重新下发。
    /// 失败次数不清零，一直超时也会走到放弃。
    private func connectionDidReset() {
        lastSentTargets = nil
        // 服务可能被系统设置关掉或已失联：重新核对注册状态并连一次，连不上时设置和面板才会出现重新安装
        refreshServiceStatus(reverify: true)
        guard mode != .automatic, !isPausedForSleep else { return }
        if policy == .soft { policy = .retrying }
        forceWrite = true
        nextAttemptUptime = max(nextAttemptUptime, uptime + 0.5)
        scheduleReconcile(at: nextAttemptUptime)
    }

    func handlePowerEvent(_ event: SystemPowerEvent) {
        switch event {
        case .willSleep:
            Self.log.notice("System will sleep: mode=\(Self.persistedToken(for: self.mode), privacy: .public) controlling=\(self.isControlling)")
            // 服务自己会在睡眠前交还风扇并拒绝睡眠中的写入；这边暂停对账和手动倒计时
            isPausedForSleep = true
            isInDarkWake = false
            sleepEpoch += 1
            reconcileTask?.cancel()
            lastSentTargets = nil
            resetCurveState()
            temperatureReading = nil
            if pausedHandBackRemaining == nil, let deadline = handBackDeadline {
                pausedHandBackRemaining = max(0, deadline.timeIntervalSinceNow)
            }
            handBackTask?.cancel()
            handBackTask = nil
            handBackDeadline = nil
        case .didWake(.dark):
            Self.log.notice("System wake (dark wake): staying paused")
            // 合盖后台唤醒（Power Nap 等）继续暂停，免得曲线在回去睡之前又抢走 SMC；
            // 用户亲自操作时才解除（见 resumeForUserActionInDarkWake）
            isInDarkWake = isPausedForSleep
        case .didWake(.full):
            Self.log.notice("System wake (full): paused=\(self.isPausedForSleep) mode=\(Self.persistedToken(for: self.mode), privacy: .public)")
            guard isPausedForSleep else { return }
            isPausedForSleep = false
            isInDarkWake = false
            wakeUptime = uptime
            // DarkWake 收的温度已过期，要等完全唤醒后的新读数
            temperatureReading = nil
            onWake?()
            // 手动倒计时等醒来后的写入确认生效再接着走（见 writeSucceeded），睡眠和重新接管的时间不算
            restartLockoutRetryBackoff()
            // 唤醒后重新下发是新的恢复请求：不沿用睡前那次操作的失败上限和次数
            if mode != .automatic { beginRequest(.retrying) }
            nextAttemptUptime = uptime + Self.wakeReapplyDelay
            scheduleReconcile(at: nextAttemptUptime)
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
        var ready = mode == .automatic && !isPausedForSleep && !operationInFlight && serviceProblem() == nil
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
        requestGeneration += 1
        beginRequest(.hard)
        resetCurveState()
        recomputeTargets()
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

    private func persistBuiltInCurves() {
        let payload = Dictionary(uniqueKeysWithValues: builtInCurves.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: FanPreferenceKey.builtInCurves)
        }
    }

    private static func clampedPercent(_ percent: Double) -> Double {
        min(max(percent, 0), 100)
    }
}
