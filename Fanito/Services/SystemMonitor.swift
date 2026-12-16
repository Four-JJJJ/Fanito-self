import AppKit
import Combine
import Foundation
import os

/// 每次完整采样都通知菜单栏，面板关着也一样
@MainActor
final class SystemSampleFeed: ObservableObject {
    @Published fileprivate(set) var snapshot = SystemSnapshot()
}

nonisolated protocol SystemSampling: Actor {
    func setPanelVisible(_ isVisible: Bool)
    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool
    ) async -> SystemSnapshot
}

extension SystemSampler: SystemSampling {}

@MainActor
final class SystemMonitor: ObservableObject {
    /// 最新一次采样。面板和设置都关着时照常更新，但不通知界面，关着的面板就不跟着每次采样重绘
    private(set) var snapshot = SystemSnapshot() {
        willSet { if showsLiveData { objectWillChange.send() } }
    }
    let feed = SystemSampleFeed()

    private let sampler: any SystemSampling
    private let defaults: UserDefaults
    private let historyURL: URL?
    private let alertMonitor: AlertMonitor
    private var timer: AnyCancellable?
    private weak var controller: FanController?
    private var modeSubscription: AnyCancellable?
    private var controlTimer: AnyCancellable?
    private var samplingControlOnly = false
    private var pendingRegularRefresh = false
    private var refreshTask: Task<Void, Never>?
    private(set) var samplingInterval: TimeInterval
    /// 面板开着没有：采样快慢和面板里的动画都看它
    @Published private(set) var isPanelVisible = false
    /// 面板或设置开着：界面要跟着每次采样刷新
    @Published private(set) var showsLiveData = false
    private var isSettingsOpen = false
    private var settingsNeedsLiveData = true

    private(set) var thermalHistory: [ThermalSample] = []
    /// 每次 thermalHistory 变更递增，图表据此跳过无意义的重算与分桶
    private(set) var thermalRevision: UInt64 = 0
    private var lastSavedThermalRevision: UInt64 = 0
    /// 上次把温度历史写盘的时间：每分钟写一次，退出时再写一次
    private var thermalSavedAt = Date()
    private var pendingForcedRefresh = false
    private var observers: [NSObjectProtocol] = []
    private var cachedLivePower = false

    /// 串行落盘队列：定时异步写与退出同步写共用同一队列，避免旧快照反覆盖新数据
    private nonisolated static let persistenceQueue = DispatchQueue(
        label: "\(FanitoService.appBundleID).thermal-history",
        qos: .utility
    )

    // 直接维护平铺历史数组，避免视图每次刷新时 7 次全量 .map/.compactMap 分配新数组
    private(set) var recentHistoryDates: [Date] = []
    private(set) var downloadHistory: [Double] = []
    private(set) var uploadHistory: [Double] = []
    private(set) var diskReadHistory: [Double] = []
    private(set) var diskWriteHistory: [Double] = []
    private(set) var gpuHistory: [Double] = []
    private(set) var gpuHistoryDates: [Date] = []
    private(set) var powerHistory: [Double] = []
    private var powerHistoryDates: [Date] = []

    private nonisolated static let log = Logger(subsystem: FanitoService.appBundleID, category: "system-monitor")

    /// 温度与风扇转速的历史点：每 5 秒一桶，保留 1 小时（最多约 720 个）
    struct ThermalSample: Codable, Sendable {
        let date: Date
        var cpu: Double?
        var gpu: Double?
        var ssd: Double?
        var battery: Double?
        var fanRPM: [Double]
        /// 这一桶里各传感器出现过的最高读数；同一桶后来的读数会覆盖上面几项，最高温不能丢
        var peak: Double?
        /// 当时按每台风扇自己的最低、最高转速换算的百分比（0…100）再取平均，风扇柱用
        var fanPercent: Double?
    }

    nonisolated static let thermalBucketSeconds: TimeInterval = 5
    nonisolated static let thermalRetention: TimeInterval = 60 * 60

    init(
        samplingInterval: TimeInterval = 0.5,
        sampler: any SystemSampling = SystemSampler(),
        defaults: UserDefaults = .standard,
        historyURL: URL? = SystemMonitor.thermalHistoryURL,
        alertMonitor: AlertMonitor? = nil
    ) {
        self.sampler = sampler
        self.defaults = defaults
        self.historyURL = historyURL
        self.alertMonitor = alertMonitor ?? AlertMonitor(defaults: defaults)
        self.samplingInterval = Self.clampedInterval(samplingInterval)
        reloadMenuBarPreference()
        // 重启后接着画上次的温度图，缺的那段图上断开
        thermalHistory = Self.loadThermalHistory(from: historyURL)
        if !thermalHistory.isEmpty { thermalRevision &+= 1 }
        lastSavedThermalRevision = thermalRevision
        refresh()
        start()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveThermalHistory(synchronous: true) }
        })
        observers.append(center.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadMenuBarPreference() }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func reloadMenuBarPreference() {
        let menuBarValue = defaults.string(forKey: PreferenceKey.menuBarValue).flatMap(MenuBarValue.init)
        cachedLivePower = (menuBarValue ?? .fanSpeed) != .fanSpeed
    }

    func connect(_ controller: FanController) {
        guard self.controller !== controller else { return }
        self.controller = controller
        controller.onWake = { [weak self] in
            guard let self else { return }
            // 睡前在途的快照即使现在才返回，也不能进入告警或调速。
            refreshTask?.cancel()
            refreshTask = nil
            pendingRegularRefresh = false
            pendingForcedRefresh = false
            alertMonitor.resetAfterSleep()
            refresh(forceSlowMetrics: true, afterWake: true)
        }
        modeSubscription = controller.$mode.sink { [weak self] mode in
            self?.updateControlTimer(mode)
        }
    }

    func start() {
        timer?.cancel()
        timer = Timer.publish(every: activeInterval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refresh() }
        if let controller { updateControlTimer(controller.mode) }
    }

    /// 慢速档额外只采温控字段，不改变面板图表、网络或磁盘的采样间隔。
    private func updateControlTimer(_ mode: FanController.Mode) {
        guard case .preset = mode, activeInterval > FanCurveControlTarget.stepInterval else {
            controlTimer = nil
            return
        }
        guard controlTimer == nil else { return }
        controlTimer = Timer.publish(every: FanCurveControlTarget.stepInterval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refresh(controlOnly: true) }
    }

    private var isLive: Bool { isPanelVisible || (isSettingsOpen && settingsNeedsLiveData) }

    private var activeInterval: TimeInterval {
        isLive ? samplingInterval : max(samplingInterval, 2)
    }

    func setPanelVisible(_ isVisible: Bool) {
        guard isPanelVisible != isVisible else { return }
        isPanelVisible = isVisible
        updateShowsLiveData()
        applyLiveness(opening: isVisible)
    }

    func setSettingsNeedsLiveData(_ needsLiveData: Bool) {
        guard settingsNeedsLiveData != needsLiveData else { return }
        settingsNeedsLiveData = needsLiveData
        guard isSettingsOpen, !isPanelVisible else { return }
        updateShowsLiveData()
        applyLiveness(opening: needsLiveData)
    }

    func setSettingsOpen(_ isOpen: Bool) {
        guard isSettingsOpen != isOpen else { return }
        isSettingsOpen = isOpen
        updateShowsLiveData()
        applyLiveness(opening: isOpen && settingsNeedsLiveData)
    }

    private func applyLiveness(opening: Bool) {
        start()
        let live = isLive
        // The forced refresh has to land after the sampler knows the panel or settings
        // window is up, otherwise it still runs the idle intervals for that first pass.
        Task { [sampler] in
            await sampler.setPanelVisible(live)
            if opening {
                refresh(forceSlowMetrics: true)
            }
        }
    }

    private func updateShowsLiveData() {
        let shows = isLive
        if showsLiveData != shows { showsLiveData = shows }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        controlTimer = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    /// 设置页可选 0.3–5 秒；0、负数、NaN 会让定时器行为不可预期。
    private static func clampedInterval(_ interval: TimeInterval) -> TimeInterval {
        interval.isFinite ? min(max(interval, 0.3), 5) : 0.5
    }

    func setSamplingInterval(_ requested: TimeInterval) {
        let interval = Self.clampedInterval(requested)
        guard samplingInterval != interval else { return }
        samplingInterval = interval
        start()
    }

    func refresh(forceSlowMetrics: Bool = false, controlOnly: Bool = false, afterWake: Bool = false) {
        if refreshTask != nil {
            if forceSlowMetrics { pendingForcedRefresh = true }
            if samplingControlOnly && !controlOnly { pendingRegularRefresh = true }
            return
        }
        samplingControlOnly = controlOnly
        let livePower = cachedLivePower || alertMonitor.needsTemperatureRefresh
        let recheckVolume = !controlOnly && alertMonitor.needsVolumeRefresh
        refreshTask = Task { [weak self, sampler] in
            let snapshot = await sampler.sample(
                forceSlowMetrics: forceSlowMetrics, livePower: livePower,
                controlOnly: controlOnly, afterWake: afterWake, recheckVolume: recheckVolume
            )
            guard !Task.isCancelled, let self else { return }
            controller?.update(with: snapshot)
            if controlOnly {
                alertMonitor.evaluateTemperature(snapshot, now: snapshot.sampledAt)
            } else {
                appendHistory(snapshot)
                self.snapshot = snapshot
                feed.snapshot = snapshot
                alertMonitor.evaluate(snapshot, now: snapshot.sampledAt)
            }
            refreshTask = nil
            if pendingForcedRefresh || pendingRegularRefresh {
                let force = pendingForcedRefresh
                pendingRegularRefresh = false
                pendingForcedRefresh = false
                refresh(forceSlowMetrics: force)
            }
        }
    }

    private func appendThermalHistory(_ snapshot: SystemSnapshot) {
        let power = snapshot.power
        // 非有限数会让 JSONEncoder 抛错、整小时存不下，按缺失处理
        func finite(_ value: Double?) -> Double? { value.flatMap { $0.isFinite ? $0 : nil } }
        let cpu = finite(power.cpuTemperatureCelsius)
        let gpu = finite(power.gpuTemperatureCelsius)
        let ssd = finite(snapshot.driveHealth.temperatureCelsius)
        let battery = finite(power.batteryTemperatureCelsius)

        var peak: Double? = cpu
        if let gpu { peak = peak.map { max($0, gpu) } ?? gpu }
        if let ssd { peak = peak.map { max($0, ssd) } ?? ssd }
        if let battery { peak = peak.map { max($0, battery) } ?? battery }

        // 时钟被往回调：只丢掉落在「未来」的那些，之前的历史照常保留
        if let last = thermalHistory.last, last.date.timeIntervalSince(snapshot.date) > Self.thermalBucketSeconds {
            thermalHistory.removeAll { $0.date > snapshot.date }
        }
        let sample = ThermalSample(
            date: snapshot.date,
            cpu: cpu,
            gpu: gpu,
            ssd: ssd,
            battery: battery,
            fanRPM: power.fans.map(\.revolutionsPerMinute).filter(\.isFinite),
            peak: peak,
            fanPercent: finite(Self.fanPercent(power.fans))
        )
        let bucket = floor(snapshot.date.timeIntervalSince1970 / Self.thermalBucketSeconds)
        if let last = thermalHistory.last,
           floor(last.date.timeIntervalSince1970 / Self.thermalBucketSeconds) == bucket {
            // 同一桶内用最新值覆盖，缺失的字段保留旧值
            let mergedPeak: Double? = if let a = sample.peak, let b = last.peak {
                max(a, b)
            } else {
                sample.peak ?? last.peak
            }
            thermalHistory[thermalHistory.count - 1] = ThermalSample(
                date: sample.date,
                cpu: sample.cpu ?? last.cpu,
                gpu: sample.gpu ?? last.gpu,
                ssd: sample.ssd ?? last.ssd,
                battery: sample.battery ?? last.battery,
                fanRPM: sample.fanRPM.isEmpty ? last.fanRPM : sample.fanRPM,
                peak: mergedPeak,
                fanPercent: sample.fanPercent ?? last.fanPercent
            )
        } else {
            thermalHistory.append(sample)
            let cutoff = snapshot.date.addingTimeInterval(-Self.thermalRetention)
            if let firstKept = thermalHistory.firstIndex(where: { $0.date >= cutoff }) {
                if firstKept > 0 { thermalHistory.removeFirst(firstKept) }
            } else {
                thermalHistory.removeAll()
            }
            if snapshot.date.timeIntervalSince(thermalSavedAt) >= 60 {
                saveThermalHistory(synchronous: false)
            }
        }
        thermalRevision &+= 1
    }

    /// 每台风扇用自己的范围换算，和风扇卡片的绿条同一算法；读不到范围的风扇不算
    private static func fanPercent(_ fans: [FanUsage]) -> Double? {
        var sum = 0.0
        var count = 0
        for fan in fans {
            guard let low = fan.minimumRPM, let high = fan.maximumRPM else { continue }
            sum += FanRPMScale.percent(forRPM: fan.revolutionsPerMinute, minimumRPM: low, maximumRPM: high)
            count += 1
        }
        return count > 0 ? sum / Double(count) : nil
    }

    // MARK: 温度历史存盘

    /// Application Support/com.seaony.Fanito/thermal-history.json
    private nonisolated static let thermalHistoryURL: URL? = {
        try? FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(FanitoService.appBundleID, isDirectory: true)
            .appendingPathComponent("thermal-history.json")
    }()

    /// 读回上次存的历史，只留最近 1 小时；第一次启动没有文件
    private static func loadThermalHistory(from url: URL?) -> [ThermalSample] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        do {
            let now = Date()
            let cutoff = now.addingTimeInterval(-thermalRetention)
            // 电池耗尽 RTC 复位或改过时间会留下未来样本，丢掉并按时间排好
            return try JSONDecoder().decode([ThermalSample].self, from: data)
                .filter { $0.date >= cutoff && $0.date <= now.addingTimeInterval(60) }
                .sorted { $0.date < $1.date }
        } catch {
            log.error("Thermal history unreadable: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private func saveThermalHistory(synchronous: Bool) {
        guard thermalRevision != lastSavedThermalRevision else { return }
        thermalSavedAt = Date()
        lastSavedThermalRevision = thermalRevision
        guard let url = historyURL else { return }
        let snapshot = thermalHistory
        if synchronous {
            Self.persistenceQueue.sync {
                Self.writeThermalHistory(snapshot, to: url)
            }
        } else {
            Self.persistenceQueue.async {
                Self.writeThermalHistory(snapshot, to: url)
            }
        }
    }

    private nonisolated static func writeThermalHistory(_ history: [ThermalSample], to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(history).write(to: url, options: .atomic)
        } catch {
            log.error("Thermal history not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func appendHistory(_ snapshot: SystemSnapshot) {
        appendThermalHistory(snapshot)
        let date = snapshot.date
        recentHistoryDates.append(date)
        downloadHistory.append(snapshot.network.downloadBytesPerSecond)
        uploadHistory.append(snapshot.network.uploadBytesPerSecond)
        diskReadHistory.append(snapshot.diskActivity.readBytesPerSecond)
        diskWriteHistory.append(snapshot.diskActivity.writeBytesPerSecond)
        if let gpu = snapshot.gpu.utilizationPercent {
            gpuHistory.append(gpu)
            gpuHistoryDates.append(date)
        }
        if let power = snapshot.power.systemLoadWatts {
            powerHistory.append(power)
            powerHistoryDates.append(date)
        }

        let recentCutoff = date.addingTimeInterval(-60)
        if let firstKept = recentHistoryDates.firstIndex(where: { $0 >= recentCutoff }) {
            if firstKept > 0 {
                recentHistoryDates.removeFirst(firstKept)
                downloadHistory.removeFirst(firstKept)
                uploadHistory.removeFirst(firstKept)
                diskReadHistory.removeFirst(firstKept)
                diskWriteHistory.removeFirst(firstKept)
            }
        } else {
            recentHistoryDates.removeAll()
            downloadHistory.removeAll()
            uploadHistory.removeAll()
            diskReadHistory.removeAll()
            diskWriteHistory.removeAll()
        }
        if let firstGPU = gpuHistoryDates.firstIndex(where: { $0 >= recentCutoff }) {
            if firstGPU > 0 {
                gpuHistoryDates.removeFirst(firstGPU)
                gpuHistory.removeFirst(firstGPU)
            }
        } else if !gpuHistoryDates.isEmpty {
            gpuHistoryDates.removeAll()
            gpuHistory.removeAll()
        }
        if let firstPower = powerHistoryDates.firstIndex(where: { $0 >= recentCutoff }) {
            if firstPower > 0 {
                powerHistoryDates.removeFirst(firstPower)
                powerHistory.removeFirst(firstPower)
            }
        } else if !powerHistoryDates.isEmpty {
            powerHistoryDates.removeAll()
            powerHistory.removeAll()
        }
    }
}
