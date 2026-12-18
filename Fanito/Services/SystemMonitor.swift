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
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool,
        demand: SamplingDemand, onThermal: (@Sendable (SystemSnapshot) async -> Void)?
    ) async -> SystemSnapshot
}

extension SystemSampler: SystemSampling {}

@MainActor
final class SystemMonitor: ObservableObject {
    /// 最新一次采样。面板和设置都关着时照常更新，但不通知界面，关着的面板就不跟着每次采样重绘
    private(set) var snapshot = SystemSnapshot(didSampleCPU: false) {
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
    private let sampleBudget: Duration
    private var regularRead: Read?
    private var controlRead: Read?
    private var lastThermalDelivery = -TimeInterval.infinity

    /// 超时后仍保留占位，直到同步内核调用真正返回。
    @MainActor
    private final class Read {
        var job: Task<Void, Never>?
        var timeout: Task<Void, Never>?
        var expired = false
        var pending = false

        deinit {
            job?.cancel()
            timeout?.cancel()
        }
    }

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
    private var savingRevision: UInt64?
    private var observers: [NSObjectProtocol] = []
    private lazy var menu = MenuBarPreferences(defaults)
    private var visibleBlocks: Set<SystemBlockID> = []
    private var keepsThermalHistory = true
    private var alertsEnabled = false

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
    nonisolated struct ThermalSample: Codable, Sendable {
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
        /// 已尝试但读取失败。没采的序列也可能为 nil，只有失败才断线。
        var failed: Set<String> = []
    }

    nonisolated struct ThermalArchive: Codable, Sendable {
        let version: Int
        let revision: UInt64
        let samples: [ThermalSample]
    }

    /// 1.4.0 及更早存盘的样本
    private nonisolated struct LegacyThermalSample: Decodable {
        let date: Date
        let cpu, gpu, ssd, battery: Double?
        let fanRPM: [Double]
        let peak, fanPercent: Double?
    }

    nonisolated static let thermalBucketSeconds: TimeInterval = 5
    nonisolated static let thermalRetention: TimeInterval = 60 * 60

    init(
        samplingInterval: TimeInterval = 0.5,
        sampler: any SystemSampling = SystemSampler(),
        defaults: UserDefaults = .standard,
        historyURL: URL? = SystemMonitor.thermalHistoryURL,
        alertMonitor: AlertMonitor? = nil,
        sampleBudget: Duration = .seconds(3)
    ) {
        self.sampler = sampler
        self.defaults = defaults
        self.historyURL = historyURL
        self.alertMonitor = alertMonitor ?? AlertMonitor(defaults: defaults)
        self.sampleBudget = sampleBudget
        self.samplingInterval = Self.clampedInterval(samplingInterval)
        reloadPreferences()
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
            MainActor.assumeIsolated { self?.reloadPreferences() }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func reloadPreferences() {
        menu = MenuBarPreferences(defaults)
        visibleBlocks = Set(SystemBlockID.allCases.filter {
            defaults.object(forKey: $0.visibilityPreference) as? Bool ?? true
        })
        keepsThermalHistory = defaults.object(forKey: PreferenceKey.showTemperature) as? Bool ?? true
        alertsEnabled = defaults.bool(forKey: PreferenceKey.notificationAlerts)
    }

    var samplingDemand: SamplingDemand {
        let control = FanThermalDemand.current
        let settings = isSettingsOpen && settingsNeedsLiveData
        func visible(_ block: SystemBlockID) -> Bool { isPanelVisible && visibleBlocks.contains(block) }
        return SamplingDemand(
            // 面板关着也照常采，区块被隐藏时才不采：打开时 CPU 第一笔才是当下的占用，GPU 也有最近一分钟的历史
            cpu: visibleBlocks.contains(.cpu) || menu.enabled.contains(.cpu) || settings || alertsEnabled,
            memory: visibleBlocks.contains(.memory) || menu.enabled.contains(.memory) || settings || alertsEnabled,
            gpu: visibleBlocks.contains(.gpu) || menu.enabled.contains(.gpu) || settings,
            network: true,
            disk: true,
            volume: visible(.storage) || menu.enabled.contains(.storage) || settings || alertsEnabled,
            power: visible(.power) || menu.enabled.contains(.power) || settings,
            ssd: keepsThermalHistory || settings || control.needsLiveSSDTemperature,
            chip: keepsThermalHistory || menu.enabled.contains(.temperature) || alertsEnabled || isLive
                || control.needsLiveChipTemperature,
            fans: keepsThermalHistory || menu.enabled.contains(.fanSpeed) || menu.showsFan || isLive || control.needsFanControlState
        )
    }

    func connect(_ controller: FanController) {
        guard self.controller !== controller else { return }
        self.controller = controller
        controller.onFreshSampleNeeded = { [weak self] in
            self?.refresh(forceSlowMetrics: true, controlOnly: true)
        }
        controller.onFanFault = { [weak alertMonitor] in alertMonitor?.notifyFanFault() }
        controller.onWake = { [weak self] in
            guard let self else { return }
            // 睡前在途的快照即使现在才返回，也不能进入告警或调速。
            discardReads()
            alertMonitor.resetAfterSleep()
            refresh(forceSlowMetrics: true, afterWake: true)
        }
        modeSubscription = controller.$mode.sink { [weak self] mode in
            self?.updateControlTimer(mode)
        }
    }

    func start() {
        timer?.cancel()
        timer = Timer.publish(every: samplingInterval, tolerance: Self.timerTolerance(for: samplingInterval),
                              on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refresh() }
        if let controller { updateControlTimer(controller.mode) }
    }

    /// 慢速档额外只采温控字段，不改变面板图表、网络或磁盘的采样间隔。
    private func updateControlTimer(_ mode: FanController.Mode) {
        let interval = FanCurveControlTarget.stepInterval
        guard mode != .automatic, samplingInterval > interval else {
            controlTimer = nil
            return
        }
        guard controlTimer == nil else { return }
        controlTimer = Timer.publish(every: interval, tolerance: Self.timerTolerance(for: interval),
                                     on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refresh(controlOnly: true) }
    }

    static func timerTolerance(for interval: TimeInterval) -> TimeInterval {
        min(interval * 0.1, 0.1)
    }

    private var isLive: Bool { isPanelVisible || (isSettingsOpen && settingsNeedsLiveData) }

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
        // 先切换采样频率，再刷新打开后的第一帧。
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
        discardReads()
    }

    private func discardReads() {
        regularRead = nil
        controlRead = nil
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
        if let current = controlOnly ? controlRead : regularRead {
            if forceSlowMetrics { current.pending = true }
            // 完整刷新正等外设时，不能连带跳过控制节拍。
            if !controlOnly, let controller, controller.mode != .automatic {
                refresh(controlOnly: true)
            }
            return
        }
        let read = Read()
        if controlOnly { controlRead = read } else { regularRead = read }
        let livePower = menu.enabled.contains(.power) || menu.enabled.contains(.temperature) || alertMonitor.needsTemperatureRefresh
        let recheckVolume = !controlOnly && alertMonitor.needsVolumeRefresh
        let demand = demandForRead(controlOnly: controlOnly, afterWake: afterWake)
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = ContinuousClock.now + sampleBudget
        let publishGap = { @MainActor [weak self] in
            guard let self else { return }
            var gap = SystemSnapshot()
            gap.sampledAt = started
            gap.cpu.isAvailable = false
            gap.didSampleCPU = !controlOnly && demand.cpu
            gap.didSampleMemory = !controlOnly && demand.memory
            gap.didSampleChip = demand.chip && lastThermalDelivery < started
            gap.didSampleSSD = demand.ssd
            gap.didSampleVolume = !controlOnly && demand.volume
            if lastThermalDelivery < started { controller?.update(with: gap) }
            publish(gap, controlOnly: controlOnly)
        }
        read.timeout = Task { [weak read] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let read else { return }
            read.expired = true
            publishGap()
        }
        read.job = Task { [weak self, weak read, sampler] in
            let snapshot = await sampler.sample(
                forceSlowMetrics: forceSlowMetrics, livePower: livePower,
                controlOnly: controlOnly, afterWake: afterWake, recheckVolume: recheckVolume,
                demand: demand,
                onThermal: { @MainActor [weak self, weak read] thermal in
                    guard let self, let read, !read.expired, ContinuousClock.now < deadline,
                          started >= lastThermalDelivery else { return }
                    lastThermalDelivery = started
                    controller?.update(with: thermal)
                }
            )
            guard let self, let read else { return }
            read.timeout?.cancel()
            let late = ContinuousClock.now >= deadline
            if !read.expired {
                // 主线程阻塞过预算时，定时器和返回值的执行顺序没有保证。
                if late { publishGap() }
                else { publish(snapshot, controlOnly: controlOnly) }
            }
            if controlOnly { controlRead = nil } else { regularRead = nil }
            if read.pending { refresh(forceSlowMetrics: true, controlOnly: controlOnly) }
            // SMART 在热帧之后才返回。另取一次热帧带上新读数，不能重用刚才的样本号。
            if !late, snapshot.didSampleSSD, FanThermalDemand.current.needsLiveSSDTemperature {
                refresh(controlOnly: true)
            }
        }
    }

    private func demandForRead(controlOnly: Bool, afterWake: Bool) -> SamplingDemand {
        var demand = samplingDemand
        // 首帧用来判定风扇拓扑和启动恢复，不能由菜单栏的选择决定。
        if controlOnly || afterWake || lastThermalDelivery == -.infinity {
            demand.chip = true
            demand.fans = true
        }
        return demand
    }

    private func publish(_ sample: SystemSnapshot, controlOnly: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if controlOnly {
            alertMonitor.evaluateTemperature(sample, now: now)
        } else {
            appendHistory(sample)
            snapshot = sample
            feed.snapshot = sample
            alertMonitor.evaluate(sample, now: now)
        }
    }

    private func appendThermalHistory(_ snapshot: SystemSnapshot) {
        let power = snapshot.power
        // 非有限数会让 JSONEncoder 抛错、整小时存不下，按缺失处理
        func finite(_ value: Double?) -> Double? { value.flatMap { $0.isFinite ? $0 : nil } }
        let frame = snapshot.thermalFrame
        func measured(_ reading: TemperatureReading?) -> Double? {
            guard let reading, reading.stamp == frame?.stamp, reading.quality != .stale else { return nil }
            return finite(reading.value)
        }
        let cpu = snapshot.didSampleChip ? measured(frame?.cpu) : nil
        let gpu = snapshot.didSampleChip ? measured(frame?.gpu) : nil
        let battery = snapshot.didSampleChip ? measured(frame?.battery) : nil
        let ssd = snapshot.didSampleSSD && !snapshot.driveHealth.temperatureIsStale ? measured(frame?.ssd) : nil
        var failed = Set<String>()
        if snapshot.didSampleChip {
            if cpu == nil { failed.insert("cpu") }
            if gpu == nil { failed.insert("gpu") }
            if battery == nil { failed.insert("battery") }
        }
        if snapshot.didSampleSSD && ssd == nil { failed.insert("ssd") }
        if power.fans.count < power.reportedFanCount { failed.insert("fan") }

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
            fanPercent: finite(Self.fanPercent(power.fans)),
            failed: failed
        )
        let bucket = floor(snapshot.date.timeIntervalSince1970 / Self.thermalBucketSeconds)
        if let last = thermalHistory.last,
           floor(last.date.timeIntervalSince1970 / Self.thermalBucketSeconds) == bucket {
            // 只有没采的序列才沿用本桶真值。失败后即使同桶恢复，也保留断点。
            let mergedPeak: Double? = if let a = sample.peak, let b = last.peak {
                max(a, b)
            } else {
                sample.peak ?? last.peak
            }
            thermalHistory[thermalHistory.count - 1] = ThermalSample(
                date: sample.date,
                cpu: snapshot.didSampleChip ? sample.cpu : last.cpu,
                gpu: snapshot.didSampleChip ? sample.gpu : last.gpu,
                ssd: snapshot.didSampleSSD ? sample.ssd : last.ssd,
                battery: snapshot.didSampleChip ? sample.battery : last.battery,
                fanRPM: sample.fanRPM,
                peak: mergedPeak,
                fanPercent: sample.fanPercent,
                failed: last.failed.union(failed)
            )
        } else {
            thermalHistory.append(sample)
            let cutoff = snapshot.date.addingTimeInterval(-Self.thermalRetention)
            if let firstKept = thermalHistory.firstIndex(where: { $0.date >= cutoff }) {
                if firstKept > 0 { thermalHistory.removeFirst(firstKept) }
            } else {
                thermalHistory.removeAll()
            }
        }
        thermalRevision &+= 1
        if snapshot.date.timeIntervalSince(thermalSavedAt) >= 60 {
            saveThermalHistory(synchronous: false)
        }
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
            let samples: [ThermalSample]
            if data.first == UInt8(ascii: "[") {
                // 1.4.0 及更早直接存样本数组、没有 failed；1.5.0 曾把它整份丢掉，升级的人丢了最近一小时曲线
                samples = try JSONDecoder().decode([LegacyThermalSample].self, from: data).map {
                    ThermalSample(date: $0.date, cpu: $0.cpu, gpu: $0.gpu, ssd: $0.ssd, battery: $0.battery,
                                  fanRPM: $0.fanRPM, peak: $0.peak, fanPercent: $0.fanPercent)
                }
            } else {
                let archive = try JSONDecoder().decode(ThermalArchive.self, from: data)
                guard archive.version == 1 else {
                    log.notice("Discarding incompatible thermal history version \(archive.version)")
                    return []
                }
                samples = archive.samples
            }
            // 电池耗尽 RTC 复位或改过时间会留下未来样本，丢掉并按时间排好
            return samples
                .filter { $0.date >= cutoff && $0.date <= now.addingTimeInterval(60) }
                .sorted { $0.date < $1.date }
        } catch {
            log.error("Thermal history unreadable: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private func saveThermalHistory(synchronous: Bool) {
        guard let url = historyURL, thermalRevision != lastSavedThermalRevision,
              synchronous || savingRevision == nil else { return }
        let archive = ThermalArchive(version: 1, revision: thermalRevision, samples: thermalHistory)
        savingRevision = archive.revision
        if synchronous {
            let success = Self.persistenceQueue.sync { Self.writeThermalHistory(archive, to: url) }
            finishSave(archive.revision, success: success)
        } else {
            Self.persistenceQueue.async { [weak self] in
                let success = Self.writeThermalHistory(archive, to: url)
                Task { @MainActor [weak self] in
                    self?.finishSave(archive.revision, success: success)
                }
            }
        }
    }

    private func finishSave(_ revision: UInt64, success: Bool) {
        guard savingRevision == revision else { return }
        savingRevision = nil
        if success {
            thermalSavedAt = Date()
            lastSavedThermalRevision = revision
        }
    }

    private nonisolated static func writeThermalHistory(_ archive: ThermalArchive, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(archive).write(to: url, options: .atomic)
            return true
        } catch {
            log.error("Thermal history not saved: \(error.localizedDescription, privacy: .private)")
            return false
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
