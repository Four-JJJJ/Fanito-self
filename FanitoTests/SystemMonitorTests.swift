import AppKit
import XCTest
@testable import Fanito

private actor ScriptedSampler: SystemSampling {
    struct Request: Sendable {
        let forced: Bool
        let livePower: Bool
        let controlOnly: Bool
        let afterWake: Bool
        let recheckVolume: Bool
    }

    private(set) var requests: [Request] = []
    private(set) var live = false
    private var samples: [SystemSnapshot]
    private let gates: [Int: Gate]

    init(_ samples: [SystemSnapshot], gates: [Int: Gate] = [:]) {
        self.samples = samples
        self.gates = gates
    }

    func setPanelVisible(_ isVisible: Bool) { live = isVisible }

    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool
    ) async -> SystemSnapshot {
        let index = requests.count
        requests.append(Request(forced: forceSlowMetrics, livePower: livePower, controlOnly: controlOnly,
                                afterWake: afterWake, recheckVolume: recheckVolume))
        if let gate = gates[index] { await gate.wait() }
        return samples[min(index, samples.count - 1)]
    }
}

@MainActor
final class SystemMonitorTests: XCTestCase {
    private let suite = "com.seaony.FanitoTests.monitor"
    private var defaults: UserDefaults!
    private var historyURL: URL!
    private var monitor: SystemMonitor!
    private var helper: FakeHelper!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        historyURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        helper = FakeHelper()
    }

    override func tearDown() async throws {
        monitor?.stop()
        monitor = nil
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: historyURL)
        FanThermalDemand.set(.init())
    }

    private func sample(_ seconds: Double, cpu: Double? = 45) -> SystemSnapshot {
        var sample = SystemSnapshot(date: Date(timeIntervalSince1970: 10000 + seconds))
        sample.power.cpuTemperatureCelsius = cpu
        sample.power.fans = [FanUsage(index: 0, name: "Test", revolutionsPerMinute: 2150,
                                      minimumRPM: 1200, maximumRPM: 5000, isManual: true)]
        sample.power.reportedFanCount = 1
        sample.network.downloadBytesPerSecond = 100 + seconds
        sample.diskActivity.writeBytesPerSecond = 200 + seconds
        return sample
    }

    private func start(_ sampler: ScriptedSampler, interval: TimeInterval = 5) {
        let alerts = AlertMonitor(defaults: defaults) { _ in XCTFail("未持续超限，不应发送通知") }
        monitor = SystemMonitor(samplingInterval: interval, sampler: sampler, defaults: defaults,
                                historyURL: historyURL, alertMonitor: alerts)
    }

    private func waitUntil(
        timeout: TimeInterval = 1, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("等待采样状态超时", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testPanelClipsGlassAndDimmingAtTheSameCornersAfterResize() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("系统玻璃需要 macOS 26") }
        start(ScriptedSampler([sample(0)]))
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        let panel = FanitoPanel(monitor: monitor, fanController: controller,
                                updates: UpdateController(bundle: Bundle(for: Self.self)),
                                isPointerOverStatusItem: { false }, openSettings: {})
        let root = try XCTUnwrap(panel.contentView)
        let glass = try XCTUnwrap(root.subviews.compactMap { $0 as? NSGlassEffectView }.first)
        let layer = try XCTUnwrap(root.layer)
        XCTAssertTrue(layer.masksToBounds)
        XCTAssertEqual(layer.cornerRadius, glass.cornerRadius)
        XCTAssertEqual(glass.cornerRadius, 16)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertTrue(panel.hasShadow)
        for height in [728, 838, 560] {
            panel.setContentSize(NSSize(width: 400, height: height))
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(glass.frame, root.bounds)
            XCTAssertEqual(glass.contentView?.frame, glass.bounds)
        }
    }

    func testServiceDisclosureMovesChartsAndReturnsToOriginalHeight() async throws {
        start(ScriptedSampler([sample(0)]))
        let service = FakeServiceManager()
        let controller = FanController(helper: helper, serviceManager: service, defaults: defaults)
        monitor.connect(controller)
        monitor.setPanelVisible(true)
        try await waitUntil { controller.serviceState == .ready && !controller.fans.isEmpty }
        let content = ContentView(monitor: monitor, fanController: controller,
                                  updates: UpdateController(bundle: Bundle(for: Self.self)), openSettings: {})
        let window = NSPanel(contentRect: NSRect(x: -30000, y: -30000, width: 400, height: 720),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = content
        var heights: [CGFloat] = []
        content.onResize = { heights.append($0) }
        content.start(maxHeight: 1200)
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            content.stop()
            monitor.setPanelVisible(false)
        }
        let scroll = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        let fans = try XCTUnwrap(document.subviews.compactMap { $0 as? FanControlSection }.first)
        let chart = try XCTUnwrap(document.subviews.compactMap { $0 as? TemperatureSection }.first)
        let initial = try XCTUnwrap(heights.last)
        let startY = chart.frame.minY
        service.status = .requiresApproval
        controller.refreshServiceStatus()
        try await waitUntil(timeout: 2) { chart.frame.minY == startY + 60 }
        XCTAssertEqual(chart.frame.minY, fans.frame.maxY + 24.5)
        XCTAssertEqual(heights.last, initial + 60)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(heights.contains { $0 > initial && $0 < initial + 60 })
        }
        service.status = .enabled
        controller.refreshServiceStatus()
        try await waitUntil(timeout: 2) { controller.serviceState == .ready && chart.frame.minY == startY }
        XCTAssertEqual(heights.last, initial)
    }

    func testManualModeReusesSingleFanBarWithoutExpandingThePanel() async throws {
        start(ScriptedSampler([sample(0)]))
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        monitor.connect(controller)
        monitor.setPanelVisible(true)
        defer { monitor.setPanelVisible(false) }
        try await waitUntil { controller.serviceState == .ready && !controller.fans.isEmpty }
        let content = ContentView(monitor: monitor, fanController: controller,
                                  updates: UpdateController(bundle: Bundle(for: Self.self)), openSettings: {})
        content.start(maxHeight: 1200)
        defer { content.stop() }
        let scroll = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        let fans = try XCTUnwrap(document.subviews.compactMap { $0 as? FanControlSection }.first)
        let chart = try XCTUnwrap(document.subviews.compactMap { $0 as? TemperatureSection }.first)
        let startY = chart.frame.minY
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual && !controller.isApplying }
        fans.refresh(active: true)
        let row = try XCTUnwrap(fans.subviews.compactMap { $0 as? FanReadoutCard }.first)
        let slider = try XCTUnwrap(row.subviews.compactMap { $0 as? NSSlider }.first)
        XCTAssertFalse(slider.isHidden)
        XCTAssertEqual(slider.frame.width, fans.frame.width)
        XCTAssertTrue(fans.subviews.compactMap { $0 as? PanelButton }.allSatisfy(\.isHidden))
        let modes = try XCTUnwrap(fans.subviews.compactMap { $0 as? PanelSegments }.first)
        XCTAssertEqual(fans.frame.height, modes.frame.maxY)
        XCTAssertLessThanOrEqual(chart.frame.minY, startY)
        controller.selectAutomatic()
        try await waitUntil { controller.activeMode == .automatic }
        fans.refresh(active: true)
        XCTAssertTrue(slider.isHidden)
    }

    func testNetworkReadoutKeepsBothRatesWhenUnitsChange() async throws {
        var first = sample(0)
        first.network.downloadBytesPerSecond = 38_000
        first.network.uploadBytesPerSecond = 24_000
        var second = sample(1)
        second.network.downloadBytesPerSecond = 2_500_000
        second.network.uploadBytesPerSecond = 12_000
        start(ScriptedSampler([first, second]))
        let block = SystemBlockView(id: .network, monitor: monitor)
        for snapshot in [first, second] {
            try await waitUntil { self.monitor.snapshot.date == snapshot.date }
            block.refresh(active: true)
            let expected = snapshot.date == first.date ? "↓ 38 KB  ↑ 24 KB" : "↓ 2.5 MB  ↑ 12 KB"
            XCTAssertEqual(block.accessibilityValue() as? String, expected)
            if snapshot.date == first.date { monitor.refresh() }
        }
    }

    func testTemperaturePreferenceChangesReadingsWithoutChangingHistory() async throws {
        start(ScriptedSampler([sample(0, cpu: 45)]))
        try await waitUntil { self.monitor.snapshot.power.cpuTemperatureCelsius == 45 }
        func reading() -> MenuBarStrip.Item {
            MenuBarStrip.Item(.temperature, style: .iconValue, fanValue: .fastest, monitor: monitor,
                              language: .english, temperatureUnit: .read(from: defaults))
        }
        let original = reading()
        XCTAssertEqual(original.value, "45°C")
        defaults.set(TemperatureUnit.fahrenheit.rawValue, forKey: PreferenceKey.temperatureUnit)
        let converted = reading()
        XCTAssertEqual(converted.value, "113°F")
        XCTAssertFalse(original.hasSameImage(as: converted))
        XCTAssertEqual(monitor.thermalHistory.last?.cpu, 45)
        XCTAssertEqual(PanelFormat.degrees(37.6, unit: .fahrenheit), "100°")
        defaults.set(TemperatureUnit.celsius.rawValue, forKey: PreferenceKey.temperatureUnit)
        XCTAssertEqual(reading(), original)
    }

    func testMenuBarRedrawsSameReadingAfterFontChange() async throws {
        start(ScriptedSampler([sample(0)]))
        try await waitUntil { self.monitor.snapshot.power.cpuTemperatureCelsius == 45 }
        let original = FanitoFont.family
        defer { FanitoFont.select(original, defaults: defaults) }
        func reading() -> MenuBarStrip.Item {
            MenuBarStrip.Item(.temperature, style: .iconValue, fanValue: .fastest, monitor: monitor, language: .english, temperatureUnit: .celsius)
        }
        let before = reading()
        XCTAssertEqual(before.value, "45°C")
        FanitoFont.select(original == "Menlo" ? "Helvetica Neue" : "Menlo", defaults: defaults)
        let after = reading()
        XCTAssertEqual(after.value, before.value)
        XCTAssertFalse(after.hasSameImage(as: before))
        XCTAssertTrue(after.hasSameImage(as: reading()))
    }

    func testSlowDisplayStillControlsFansWithoutPublishingExtraHistory() async throws {
        let sampler = ScriptedSampler([sample(0, cpu: 35), sample(2, cpu: 90)])
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        start(sampler)
        monitor.connect(controller)
        try await waitUntil { controller.serviceState == .ready && !controller.fans.isEmpty }
        controller.selectPreset(.builtIn(.strong))
        try await waitUntil(timeout: 4) { self.helper.writes.count >= 2 }
        let requests = await sampler.requests
        XCTAssertEqual(requests.map(\.controlOnly), [false, true])
        XCTAssertEqual(helper.writes.map { $0[0] }, [1580, 1770])
        XCTAssertEqual(monitor.feed.snapshot.power.cpuTemperatureCelsius, 35)
        XCTAssertEqual(controller.controlTemperature, 90)
        XCTAssertEqual(monitor.recentHistoryDates.count, 1)
    }

    func testForcedRefreshCoalescesAndRegularRefreshSurvivesControlOverlap() async throws {
        let first = Gate(), control = Gate()
        defer { first.open(); control.open() }
        let sampler = ScriptedSampler([sample(0), sample(5), sample(7), sample(10)], gates: [0: first, 2: control])
        start(sampler)
        try await waitUntil { await sampler.requests.count == 1 }
        monitor.refresh(forceSlowMetrics: true)
        monitor.refresh(forceSlowMetrics: true)
        first.open()
        try await waitUntil { self.monitor.downloadHistory == [100, 105] }
        monitor.refresh(controlOnly: true)
        try await waitUntil { await sampler.requests.count == 3 }
        monitor.refresh()
        control.open()
        try await waitUntil { self.monitor.downloadHistory == [100, 105, 110] }
        let requests = await sampler.requests
        XCTAssertEqual(requests.map(\.forced), [false, true, false, false])
        XCTAssertEqual(requests.map(\.controlOnly), [false, false, true, false])
    }

    func testWakeDiscardsInflightReadingAndRequestsFreshData() async throws {
        let stale = Gate()
        defer { stale.open() }
        let sampler = ScriptedSampler([sample(0, cpu: 99), sample(10, cpu: 40)], gates: [0: stale])
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        start(sampler)
        monitor.connect(controller)
        try await waitUntil { await sampler.requests.count == 1 }
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.dark))
        controller.handlePowerEvent(.didWake(.full))
        try await waitUntil { self.monitor.snapshot.power.cpuTemperatureCelsius == 40 }
        stale.open()
        monitor.refresh()
        try await waitUntil { self.monitor.recentHistoryDates.count == 2 }
        let requests = await sampler.requests
        XCTAssertEqual(requests.map(\.afterWake), [false, true, false])
        XCTAssertTrue(requests[1].forced)
        XCTAssertEqual(monitor.downloadHistory, [110, 110])
        XCTAssertEqual(monitor.thermalHistory.last?.peak, 40)
    }

    func testStaticSettingsStayIdleAndLiveSettingsForceRefresh() async throws {
        let sampler = ScriptedSampler([sample(0), sample(1), sample(2)])
        start(sampler)
        try await waitUntil { self.monitor.thermalRevision == 1 }
        monitor.setSamplingInterval(1)
        monitor.setSettingsNeedsLiveData(false)
        monitor.setSettingsOpen(true)
        XCTAssertFalse(monitor.showsLiveData)
        monitor.setSettingsNeedsLiveData(true)
        try await waitUntil { self.monitor.thermalRevision == 2 }
        let live = await sampler.live
        XCTAssertTrue(live)
        monitor.setPanelVisible(true)
        monitor.setSettingsOpen(false)
        XCTAssertTrue(monitor.showsLiveData)
        try await waitUntil { self.monitor.thermalRevision == 3 }
        monitor.setPanelVisible(false)
        try await waitUntil { await !sampler.live }
        XCTAssertFalse(monitor.showsLiveData)
        let requests = await sampler.requests
        XCTAssertEqual(requests.map(\.forced), [false, true, true])
    }

    func testAlertCrossingsRequestOnlyOutstandingRechecks() async throws {
        defaults.set(true, forKey: PreferenceKey.notificationAlerts)
        var high = sample(0, cpu: 95)
        high.volumes = [VolumeUsage(name: "Root", mountPath: "/", format: nil, totalBytes: 100, availableBytes: 1)]
        let sampler = ScriptedSampler([high, sample(2), sample(4)])
        start(sampler)
        try await waitUntil { self.monitor.thermalRevision == 1 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 2 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 3 }
        let requests = await sampler.requests
        XCTAssertEqual(requests.map(\.livePower), [false, true, false])
        XCTAssertEqual(requests.map(\.recheckVolume), [false, true, false])
    }

    func testThermalBucketPreservesPeakAndTrimsIndependentSeries() async throws {
        var first = sample(0, cpu: 80)
        first.power.gpuTemperatureCelsius = 70
        first.power.systemLoadWatts = 12
        first.gpu.utilizationPercent = 51
        var second = sample(4, cpu: 43)
        second.power.fans = []
        let sampler = ScriptedSampler([first, second, sample(61), sample(3605)])
        start(sampler)
        try await waitUntil { self.monitor.thermalRevision == 1 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 2 }
        XCTAssertEqual(monitor.thermalHistory.count, 1)
        let bucket = try XCTUnwrap(monitor.thermalHistory.last)
        XCTAssertEqual(bucket.cpu, 43)
        XCTAssertEqual(bucket.gpu, 70)
        XCTAssertEqual(bucket.peak, 80)
        XCTAssertEqual(bucket.fanPercent, 25)
        XCTAssertEqual(bucket.fanRPM, [2150])
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 3 }
        XCTAssertEqual(monitor.downloadHistory, [104, 161])
        XCTAssertEqual(monitor.diskWriteHistory, [204, 261])
        XCTAssertTrue(monitor.powerHistory.isEmpty)
        XCTAssertTrue(monitor.gpuHistory.isEmpty)
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 4 }
        XCTAssertEqual(monitor.thermalHistory.map(\.date), [sample(61).date, sample(3605).date])
    }

    func testHistoryOnDiskContainsLastBucketAndRetainsPeakAcrossRestart() async throws {
        let startTime = floor(Date.now.timeIntervalSince1970 / 5) * 5 - 120
        var first = sample(0, cpu: 90)
        first.date = Date(timeIntervalSince1970: startTime)
        var second = sample(2, cpu: 55)
        second.date = first.date.addingTimeInterval(2)
        var later = sample(70, cpu: 42)
        later.date = first.date.addingTimeInterval(70)
        let sampler = ScriptedSampler([first, second, later])
        start(sampler)
        try await waitUntil { self.monitor.thermalRevision == 1 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 2 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 3 }
        // 样本都在过去，不会触发定时存盘，用退出通知同步落盘
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        monitor.stop()
        start(sampler)
        XCTAssertEqual(monitor.thermalHistory.map(\.cpu), [55, 42])
        XCTAssertEqual(monitor.thermalHistory.map(\.peak), [90, 42])
    }

    func testNoSamplesAfterWakeStillHandsBackAtRenewedDeadline() async throws {
        let oldDeadline = Gate(), wakeDelay = Gate(), newDeadline = Gate(), extensionDelay = Gate()
        defer { oldDeadline.open(); wakeDelay.open(); newDeadline.open(); extensionDelay.open() }
        var now = 100.0
        var timeoutCount = 0
        var waitingForExtension = false
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults,
                                       clock: { now }, sleep: { delay in
            switch delay {
            case 2: await wakeDelay.wait()
            case 30:
                timeoutCount += 1
                await (timeoutCount == 1 ? oldDeadline : newDeadline).wait()
            case 20:
                waitingForExtension = true
                await extensionDelay.wait()
            default: XCTFail("意外的等待时长 \(delay)")
            }
        })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: sample(0))
        controller.selectPreset(.builtIn(.balanced))
        try await waitUntil { timeoutCount == 1 && !controller.isApplying }
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.full))
        controller.update(with: sample(1))
        now += 2
        wakeDelay.open()
        oldDeadline.open()
        try await waitUntil { self.helper.writes.count == 2 && timeoutCount == 2 && !controller.isApplying }
        now += 18
        controller.update(with: sample(20))
        now += 10
        newDeadline.open()
        try await waitUntil { waitingForExtension }
        XCTAssertEqual(helper.restores, 0)
        now += 20
        extensionDelay.open()
        try await waitUntil { self.helper.restores == 1 && !controller.isApplying }
        XCTAssertEqual(controller.activeMode, .automatic)
        XCTAssertNotNil(controller.lastError)
    }

    func testHistoryReloadDropsExpiredSamplesAndRecoversFromCorruptJSON() async throws {
        let now = Date()
        let saved = [SystemMonitor.ThermalSample(date: now.addingTimeInterval(-3700), cpu: 98, fanRPM: []),
                     SystemMonitor.ThermalSample(date: now.addingTimeInterval(-90), cpu: 42, fanRPM: [1600])]
        try JSONEncoder().encode(saved).write(to: historyURL)
        var next = sample(0)
        next.date = now
        let sampler = ScriptedSampler([next])
        start(sampler)
        XCTAssertEqual(monitor.thermalHistory.map(\.cpu), [42])
        monitor.stop()
        try Data("broken".utf8).write(to: historyURL)
        start(sampler)
        try await waitUntil { self.monitor.thermalHistory.count == 1 }
        XCTAssertEqual(monitor.thermalHistory.first?.cpu, 45)
    }

    func testHistoryReloadDropsFutureSamplesAndSortsByTime() throws {
        let now = Date()
        let saved = [SystemMonitor.ThermalSample(date: now.addingTimeInterval(-10), cpu: 2, fanRPM: []),
                     SystemMonitor.ThermalSample(date: now.addingTimeInterval(7200), cpu: 99, fanRPM: []),
                     SystemMonitor.ThermalSample(date: now.addingTimeInterval(-60), cpu: 1, fanRPM: [])]
        try JSONEncoder().encode(saved).write(to: historyURL)
        start(ScriptedSampler([sample(0)]))
        XCTAssertEqual(monitor.thermalHistory.map(\.cpu), [1, 2])
    }

    func testClockRollbackOnlyDropsSamplesFromTheFuture() async throws {
        var kept = sample(0, cpu: 30)
        kept.date = Date(timeIntervalSince1970: 96_500)
        var later = sample(0)
        later.date = Date(timeIntervalSince1970: 100_000)
        var earlier = sample(0, cpu: 50)
        earlier.date = Date(timeIntervalSince1970: 98_000)
        start(ScriptedSampler([kept, later, earlier]))
        try await waitUntil { self.monitor.thermalRevision == 1 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 2 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 3 }
        XCTAssertEqual(monitor.thermalHistory.map(\.date), [kept.date, earlier.date], "只丢晚于新样本的，更早的保留")
    }

    func testNonFiniteReadingsAreTreatedAsMissingAndHistoryStillSaves() async throws {
        let startTime = floor(Date.now.timeIntervalSince1970 / 5) * 5
        var first = sample(0, cpu: .infinity)
        first.date = Date(timeIntervalSince1970: startTime)
        var later = sample(70, cpu: 42)
        later.date = first.date.addingTimeInterval(70)
        start(ScriptedSampler([first, later]))
        try await waitUntil { self.monitor.thermalRevision == 1 }
        XCTAssertNil(monitor.thermalHistory.last?.cpu)
        monitor.refresh()
        try await waitUntil { FileManager.default.fileExists(atPath: self.historyURL.path) }
        let saved = try JSONDecoder().decode([SystemMonitor.ThermalSample].self, from: Data(contentsOf: historyURL))
        XCTAssertEqual(saved.count, 2)
    }

    func testSamplingIntervalIsClamped() {
        start(ScriptedSampler([sample(0)]), interval: 0)
        XCTAssertEqual(monitor.samplingInterval, 0.3)
        monitor.setSamplingInterval(-1)
        XCTAssertEqual(monitor.samplingInterval, 0.3)
        monitor.setSamplingInterval(.nan)
        XCTAssertEqual(monitor.samplingInterval, 0.5)
        monitor.setSamplingInterval(100)
        XCTAssertEqual(monitor.samplingInterval, 5)
        monitor.setSamplingInterval(1)
        XCTAssertEqual(monitor.samplingInterval, 1)
    }
}
