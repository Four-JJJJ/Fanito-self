import AppKit
import os
import XCTest
@testable import Fanito

private actor ScriptedSampler: SnapshotSampler {
    private var epoch: UInt64 = 0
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
        if afterWake { epoch += 1 }
        let stamp = SampleStamp(epoch: epoch, sampleID: UInt64(index + 1),
                                capturedAt: ProcessInfo.processInfo.systemUptime)
        requests.append(Request(forced: forceSlowMetrics, livePower: livePower, controlOnly: controlOnly,
                                afterWake: afterWake, recheckVolume: recheckVolume))
        if let gate = gates[index] { await gate.wait() }
        let source = samples[min(index, samples.count - 1)]
        return await Self.stamped(source, stamp: stamp)
    }

    @MainActor
    private static func stamped(_ source: SystemSnapshot, stamp: SampleStamp) -> SystemSnapshot {
        var snapshot = source
        snapshot.sampledAt = stamp.capturedAt
        func reading(_ value: Double?) -> TemperatureReading? {
            value.flatMap { .single(source: "SMC", name: "T", value: $0, stamp: stamp) }
        }
        if snapshot.thermalFrame == nil {
            snapshot.thermalFrame = ThermalFrame(
                stamp: stamp, cpu: reading(snapshot.power.cpuTemperatureCelsius),
                gpu: reading(snapshot.power.gpuTemperatureCelsius),
                ssd: reading(snapshot.driveHealth.temperatureCelsius),
                battery: reading(snapshot.power.batteryTemperatureCelsius), pressure: .nominal
            )
        }
        snapshot.thermalPressure = .nominal
        return snapshot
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
        sample.power.reportedFanCountIsKnown = true
        sample.power.forceTestCapability = .absent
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

    func testManualModeShowsTheSpeedSliderOnlyInManual() async throws {
        defaults.set(AutomaticRestoreDuration.never.rawValue, forKey: FanPreferenceKey.automaticRestoreDuration)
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
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual && !controller.isApplying }
        fans.refresh(active: true)
        let row = try XCTUnwrap(fans.subviews.compactMap { $0 as? FanReadoutCard }.first)
        let slider = try XCTUnwrap(row.subviews.compactMap { $0 as? NSSlider }.first)
        XCTAssertFalse(slider.isHidden)
        XCTAssertTrue(fans.subviews.compactMap { $0 as? PanelButton }.allSatisfy(\.isHidden))
        controller.selectAutomatic()
        try await waitUntil { controller.activeMode == .automatic }
        fans.refresh(active: true)
        XCTAssertTrue(slider.isHidden)
    }

    func testFanlessPanelDrawsSeparatorsOnlyBetweenSections() async throws {
        var fanless = sample(0)
        fanless.power.fans = []
        fanless.power.reportedFanCount = 0
        let date = fanless.date
        start(ScriptedSampler([fanless]))
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        monitor.connect(controller)
        monitor.setPanelVisible(true)
        defer { monitor.setPanelVisible(false) }
        try await waitUntil { self.monitor.snapshot.date == date }
        let content = ContentView(monitor: monitor, fanController: controller,
                                  updates: UpdateController(bundle: Bundle(for: Self.self)), openSettings: {})
        content.start(maxHeight: 1200)
        defer { content.stop() }
        let scroll = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView as? PanelDocument)
        XCTAssertTrue(try XCTUnwrap(document.subviews.compactMap { $0 as? FanControlSection }.first).isHidden)
        let sections = document.subviews.filter { !$0.isHidden }
        XCTAssertEqual(document.separators.count, sections.count - 1, "标题栏已有分隔线，第一个区块上方不应再画")
        for line in document.separators {
            XCTAssertTrue(sections.contains { $0.frame.maxY <= line } && sections.contains { $0.frame.minY >= line },
                          "分隔线应夹在两个区块之间")
        }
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
        let sampler = ScriptedSampler([sample(0, cpu: 35), sample(1, cpu: 35), sample(3, cpu: 96)])
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        start(sampler)
        monitor.connect(controller)
        try await waitUntil { controller.serviceState == .ready && !controller.fans.isEmpty }
        controller.selectPreset(.builtIn(.strong))
        try await waitUntil(timeout: 4) { self.helper.writes.count >= 2 }
        let requests = await sampler.requests
        XCTAssertEqual(requests.map(\.controlOnly), [false, true, true])
        XCTAssertTrue(requests[1].forced)
        XCTAssertEqual(helper.writes.map { $0[0] }, [1580, 5000])
        XCTAssertEqual(monitor.feed.snapshot.power.cpuTemperatureCelsius, 35)
        XCTAssertEqual(controller.controlTemperature, 96)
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

    func testPendingPeripheralRefreshCannotDelayControlFrame() async throws {
        let blocked = Gate()
        defer { blocked.open() }
        let sampler = ScriptedSampler([sample(0), sample(2)], gates: [0: blocked])
        start(sampler)
        try await waitUntil { await sampler.requests.count == 1 }
        monitor.refresh(controlOnly: true)
        try await waitUntil { await sampler.requests.contains(where: \.controlOnly) }
        XCTAssertTrue(monitor.downloadHistory.isEmpty)
    }

    func testTimedOutReadPublishesGapAndDoesNotQueueMoreWorkers() async throws {
        let blocked = Gate()
        defer { blocked.open() }
        var recovered = sample(5, cpu: 35)
        recovered.date = Date().addingTimeInterval(5)
        let sampler = ScriptedSampler([sample(0, cpu: 99), recovered], gates: [0: blocked])
        monitor = SystemMonitor(samplingInterval: 5, sampler: sampler, defaults: defaults, historyURL: nil,
                                alertMonitor: AlertMonitor(defaults: defaults) { _ in XCTFail() },
                                sampleBudget: .milliseconds(100))
        try await waitUntil { self.monitor.thermalHistory.last?.failed.contains("cpu") == true }
        for _ in 0..<100 { monitor.refresh(forceSlowMetrics: true) }
        let requests = await sampler.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertNil(monitor.snapshot.thermalFrame)
        XCTAssertFalse(monitor.snapshot.cpu.isAvailable)
        blocked.open()
        try await waitUntil { self.monitor.snapshot.power.cpuTemperatureCelsius == 35 }
        XCTAssertEqual(monitor.thermalRevision, 2, "超时后丢弃迟到的 99°C，只接受合并后的重试")
    }

    func testGPUKeepsSamplingWhileThePanelIsClosed() async throws {
        // 面板关着也要采 GPU 占用，否则重新打开时没有最近一分钟的历史，曲线只能从最右边慢慢长出来
        start(ScriptedSampler([sample(0)]))
        XCTAssertFalse(monitor.isPanelVisible)
        XCTAssertTrue(monitor.samplingDemand.gpu)
    }

    func testCPUAndMemoryKeepSamplingWhileThePanelIsClosed() async throws {
        // 面板关着不采 CPU，打开后第一笔占用是关着这段时间的平均值
        start(ScriptedSampler([sample(0)]))
        XCTAssertFalse(monitor.isPanelVisible)
        XCTAssertTrue(monitor.samplingDemand.cpu && monitor.samplingDemand.memory)
    }

    func testClosedPanelSamplesAtTheChosenInterval() async throws {
        // 面板关着曾降到 2 秒一次，GPU 小图一分钟只攒 30 个点，打开时只有右半截
        let sampler = ScriptedSampler([sample(0)])
        start(sampler, interval: 0.3)
        XCTAssertFalse(monitor.isPanelVisible)
        try await waitUntil(timeout: 1.5) { await sampler.requests.count >= 4 }
    }

    func testMenuBarPreservesLegacySelectionAndIndependentStylesAfterReordering() {
        defaults.set("temperature", forKey: PreferenceKey.menuBarValue)
        defaults.set("graphValue", forKey: PreferenceKey.menuBarStyle)
        defaults.set("average", forKey: PreferenceKey.menuBarFanValue)
        let original = MenuBarPreferences(defaults)
        XCTAssertEqual(original.visible, [.temperature])
        XCTAssertEqual(original.style(for: .temperature), .graphValue)
        XCTAssertEqual(original.fan, .average)

        defaults.set(true, forKey: MenuBarValue.network.visibilityKey)
        defaults.set("outgoing", forKey: MenuBarValue.network.styleKey)
        original.move(.network, to: .temperature, defaults: defaults)
        let reordered = MenuBarPreferences(defaults)
        XCTAssertEqual(reordered.visible, [.network, .temperature])
        defaults.set(false, forKey: MenuBarValue.network.visibilityKey)
        defaults.set(false, forKey: MenuBarValue.temperature.visibilityKey)
        let empty = MenuBarPreferences(defaults)
        XCTAssertTrue(empty.visible.isEmpty)
        XCTAssertTrue(empty.showsFan)
        defaults.set(true, forKey: MenuBarValue.temperature.visibilityKey)
        defaults.set(true, forKey: MenuBarValue.network.visibilityKey)
        XCTAssertEqual(MenuBarPreferences(defaults), reordered)
        XCTAssertEqual(reordered.style(for: .network), .outgoing)
        XCTAssertEqual(reordered.style(for: .temperature), .graphValue)
    }

    func testMenuBarDefaultsToTemperatureWithoutOverridingSavedChoices() {
        MenuBarPreferences.pinDefaultMetric(defaults)
        XCTAssertEqual(MenuBarPreferences(defaults).visible, [.temperature])
        MenuBarPreferences(defaults).setEnabled(true, for: .cpu, defaults: defaults)
        MenuBarPreferences.pinDefaultMetric(defaults)
        XCTAssertEqual(MenuBarPreferences(defaults).visible, [.temperature, .cpu], "新用户开启其他指标后，温度仍应保持开启")

        // 旧版和 1.6.0 存下的任何菜单栏设置都表示用户看着风扇转速改过，默认不能被换掉。
        let saved: [(String, Any)] = [
            (PreferenceKey.menuBarStyle, "graphValue"), (PreferenceKey.menuBarFanValue, "average"),
            (PreferenceKey.menuBarOrder, ["power", "fanSpeed"]), (MenuBarValue.cpu.visibilityKey, true),
            (MenuBarValue.fanSpeed.styleKey, "value"), (MenuBarValue.memory.capacityKey, "percent"),
        ]
        for (key, value) in saved {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(value, forKey: key)
            MenuBarPreferences.pinDefaultMetric(defaults)
            XCTAssertTrue(MenuBarPreferences(defaults).enabled.contains(.fanSpeed), "\(key) 已保存时应保留风扇转速")
            XCTAssertFalse(MenuBarPreferences(defaults).enabled.contains(.temperature), "\(key) 已保存时不应自动加上温度")
        }

        defaults.removePersistentDomain(forName: suite)
        defaults.set("power", forKey: PreferenceKey.menuBarValue)
        MenuBarPreferences.pinDefaultMetric(defaults)
        XCTAssertEqual(defaults.string(forKey: PreferenceKey.menuBarValue), "power")
        XCTAssertEqual(MenuBarPreferences(defaults).visible, [.power])
    }

    func testMenuOrderKeepsExistingReadingsAheadOfNewOnes() {
        let saved = ["fanSpeed", "power", "cpu", "temperature", "network"]
        defaults.set(saved, forKey: PreferenceKey.menuBarOrder)
        defaults.set("temperature", forKey: PreferenceKey.menuBarValue)
        defaults.set(true, forKey: MenuBarValue.power.visibilityKey)
        let previous = MenuBarPreferences(defaults)
        XCTAssertEqual(Array(previous.order.prefix(2)), [.power, .temperature])
        XCTAssertEqual(defaults.stringArray(forKey: PreferenceKey.menuBarOrder), saved)

        previous.move(.temperature, to: .power, defaults: defaults)
        MenuBarPreferences(defaults).setEnabled(true, for: .disk, defaults: defaults)
        MenuBarPreferences(defaults).setEnabled(true, for: .fanSpeed, defaults: defaults)
        let restored = MenuBarPreferences(defaults)
        XCTAssertEqual(restored.visible, [.temperature, .power, .disk, .fanSpeed])
        XCTAssertEqual(Array(restored.order.prefix(restored.enabled.count)), restored.visible)
    }

    func testMenuRatesKeepDirectionsSeparateFromValues() async throws {
        var snapshot = sample(0)
        snapshot.diskActivity = DiskActivity(readBytesPerSecond: 16_000, writeBytesPerSecond: 1_900_000)
        snapshot.diskActivity.hasReadRate = true
        snapshot.diskActivity.hasWriteRate = true
        snapshot.network = NetworkUsage(downloadBytesPerSecond: 12_300_000, uploadBytesPerSecond: 856_000, isAvailable: true)
        start(ScriptedSampler([snapshot]))
        try await waitUntil { self.monitor.snapshot.date == snapshot.date }

        func check(_ metric: MenuBarValue, _ incoming: Double, _ outgoing: Double, _ first: String, _ second: String) {
            func item(_ style: MenuBarDisplayStyle) -> MenuBarStrip.Item {
                MenuBarStrip.Item(metric, style: style, fanValue: .fastest, monitor: monitor, language: .english)
            }
            let both = item(.both)
            XCTAssertEqual(both.parts.map(\.text), [PanelFormat.rate(incoming), PanelFormat.rate(outgoing)])
            XCTAssertNotNil(both.parts.first?.graphic)
            XCTAssertNotNil(both.parts.last?.graphic)
            XCTAssertNotEqual(both.parts.first?.graphic, both.parts.last?.graphic)
            XCTAssertEqual(item(.incoming).parts, Array(both.parts.prefix(1)))
            XCTAssertEqual(item(.outgoing).parts, Array(both.parts.suffix(1)))
            XCTAssertTrue(item(.incoming).accessibilityLabel.contains(first + " " + PanelFormat.rate(incoming)))
            XCTAssertTrue(item(.outgoing).accessibilityLabel.contains(second + " " + PanelFormat.rate(outgoing)))
        }
        check(.disk, 16_000, 1_900_000, "Read", "Write")
        check(.network, 12_300_000, 856_000, "Download", "Upload")
    }

    func testStackedNetworkStyleRestoresAndReadsUploadFirst() async throws {
        var snapshot = sample(0, cpu: 42)
        snapshot.network = NetworkUsage(downloadBytesPerSecond: 2_000_000, uploadBytesPerSecond: 91_000, isAvailable: true)
        var idle = sample(1)
        idle.network = NetworkUsage(downloadBytesPerSecond: 0, uploadBytesPerSecond: 450, isAvailable: true)
        start(ScriptedSampler([snapshot, idle]))
        try await waitUntil { self.monitor.snapshot.date == snapshot.date }

        defaults.set("temperature", forKey: PreferenceKey.menuBarValue)
        defaults.set(true, forKey: MenuBarValue.network.visibilityKey)
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        let page = DisplaySettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        page.refresh(defaults: defaults)
        func children(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(children) }
        let preview = try XCTUnwrap(children(page).compactMap { $0 as? MenuBarStrip }.first)
        preview.onSelect?(.network)
        let button = try XCTUnwrap(children(page).compactMap { $0 as? NSButton }
            .first { $0.title == MenuBarDisplayStyle.stacked.title(for: .network) })
        button.performClick(nil)
        page.refresh(defaults: defaults)

        let menu = MenuBarPreferences(defaults)
        XCTAssertEqual(menu.style(for: .network), .stacked)
        XCTAssertEqual(menu.style(for: .disk), .both)
        let item = try XCTUnwrap(MenuBarStrip.Item.visible(menu, monitor: monitor).first { $0.metric == .network })
        XCTAssertEqual(item.parts.map(\.networkRate), [91_000, 2_000_000])
        let upload = FanitoLocalization.string("Upload") + " " + PanelFormat.rate(91_000)
        let download = FanitoLocalization.string("Download") + " " + PanelFormat.rate(2_000_000)
        XCTAssertEqual(item.value, upload + "  " + download)
        XCTAssertTrue(preview.accessibilityLabel()?.contains(item.value) == true)

        monitor.refresh()
        try await waitUntil { self.monitor.snapshot.date == idle.date }
        let updated = try XCTUnwrap(MenuBarStrip.Item.visible(menu, monitor: monitor).first { $0.metric == .network })
        XCTAssertEqual(updated.parts.map(\.text), ["450 B/s", "0 B/s"])
    }

    func testMenuNetworkPulsesFollowDirectionAndStopIndependently() async throws {
        var snapshot = sample(0)
        snapshot.network = NetworkUsage(downloadBytesPerSecond: 0, uploadBytesPerSecond: 2_100_000, isAvailable: true)
        start(ScriptedSampler([snapshot]))
        try await waitUntil { self.monitor.snapshot.date == snapshot.date }
        func item(_ style: MenuBarDisplayStyle) -> MenuBarStrip.Item {
            MenuBarStrip.Item(.network, style: style, fanValue: .fastest, monitor: monitor, language: .english)
        }
        let strip = MenuBarStrip(items: [item(.both)], playsFan: false)
        let overlay = try XCTUnwrap(strip.subviews.compactMap { $0 as? MenuBarMotionOverlayView }.first)
        func pulses() -> [MenuBarNetworkPulse] {
            overlay.layer?.sublayers?.compactMap { $0 as? MenuBarNetworkPulse } ?? []
        }
        let download = try XCTUnwrap(pulses().first { $0.glyph.affineTransform().d > 0 })
        let upload = try XCTUnwrap(pulses().first { $0.glyph.affineTransform().d < 0 })
        XCTAssertEqual(download.glyph.speed, 0)
        if !MenuBarMotionPlayback.shared.isPaused { XCTAssertGreaterThan(upload.glyph.speed, 0) }
        strip.update(items: [item(.stacked)])
        XCTAssertEqual(download.glyph.speed, 0)
        if !MenuBarMotionPlayback.shared.isPaused { XCTAssertGreaterThan(upload.glyph.speed, 0) }
        strip.update(items: [item(.outgoing)])
        XCTAssertNil(download.superlayer)
        XCTAssertTrue(pulses().first === upload)
        strip.update(items: [item(.incoming)])
        XCTAssertNil(upload.superlayer)
        XCTAssertEqual(pulses().first?.glyph.speed, 0)
    }

    func testMenuReadingsSurviveHiddenPanelBlocksAndMissingSamples() async throws {
        for key in [PreferenceKey.showTemperature, PreferenceKey.showCPU, PreferenceKey.showGPU,
                    PreferenceKey.showMemory, PreferenceKey.showStorage] {
            defaults.set(false, forKey: key)
        }
        for metric in MenuBarValue.allCases { defaults.set(true, forKey: metric.visibilityKey) }
        defaults.set("outgoing", forKey: MenuBarValue.network.styleKey)
        defaults.set("percent", forKey: MenuBarValue.memory.capacityKey)
        var first = sample(0)
        first.cpu.total = 25
        first.gpu.utilizationPercent = 37
        first.memory = MemoryUsage(totalBytes: 400, usedBytes: 100)
        first.volumes = [VolumeUsage(mountPath: "/", format: nil, totalBytes: 1_000_000_000_000,
                                     availableBytes: 256_000_000_000)]
        first.network = NetworkUsage(downloadBytesPerSecond: 12_300_000, uploadBytesPerSecond: 856_000, isAvailable: true)
        var missing = sample(1)
        missing.didSampleCPU = false
        start(ScriptedSampler([first, missing]))
        try await waitUntil { self.monitor.snapshot.date == first.date }
        let demand = monitor.samplingDemand
        XCTAssertTrue(demand.cpu && demand.gpu && demand.memory && demand.volume && demand.power && demand.chip)
        func reading(_ metric: MenuBarValue) -> MenuBarStrip.Item? {
            MenuBarStrip.Item.visible(MenuBarPreferences(defaults), monitor: monitor).first { $0.metric == metric }
        }
        XCTAssertEqual(reading(.cpu)?.value, "25%")
        XCTAssertEqual(reading(.gpu)?.value, "37%")
        XCTAssertEqual(reading(.memory)?.value, "25%")
        XCTAssertEqual(reading(.storage)?.value, PanelFormat.capacity(256_000_000_000))
        XCTAssertEqual(reading(.network)?.parts.map(\.text), [PanelFormat.rate(856_000)])
        XCTAssertNil(reading(.temperature)?.fanTurnsPerSecond)
        XCTAssertNotNil(reading(.fanSpeed)?.fanTurnsPerSecond)
        monitor.refresh()
        try await waitUntil { self.monitor.snapshot.date == missing.date }
        XCTAssertEqual(reading(.network)?.parts.map(\.text), ["—"])
        XCTAssertEqual(reading(.storage)?.value, "—")
        XCTAssertEqual(reading(.memory)?.value, "—")
        XCTAssertEqual(reading(.cpu)?.value, "—")
        XCTAssertEqual(reading(.disk)?.parts.map(\.text), ["—", "—"])
    }

    func testDemandCombinesVisibleBlocksAlertsMenuAndControl() async throws {
        defaults.set(false, forKey: PreferenceKey.showTemperature)
        defaults.set(false, forKey: PreferenceKey.showGPU)
        defaults.set(false, forKey: PreferenceKey.showCPU)
        defaults.set(false, forKey: PreferenceKey.showMemory)
        defaults.set(MenuBarValue.power.rawValue, forKey: PreferenceKey.menuBarValue)
        start(ScriptedSampler([sample(0)]))
        let idle = monitor.samplingDemand
        XCTAssertTrue(idle.power)
        XCTAssertTrue(idle.network && idle.disk)
        XCTAssertFalse(idle.cpu || idle.memory || idle.gpu || idle.volume)
        XCTAssertFalse(idle.chip || idle.ssd)
        defaults.set(true, forKey: PreferenceKey.notificationAlerts)
        try await waitUntil { self.monitor.samplingDemand.cpu }
        let alarms = monitor.samplingDemand
        XCTAssertTrue(alarms.chip && alarms.memory && alarms.volume)
        XCTAssertTrue(alarms.disk && alarms.network)
        XCTAssertFalse(alarms.ssd)
        monitor.setPanelVisible(true)
        let visible = monitor.samplingDemand
        XCTAssertTrue(visible.network && visible.disk && visible.fans)
        XCTAssertFalse(visible.gpu)
        FanThermalDemand.set(.init(needsLiveChipTemperature: true, needsLiveSSDTemperature: true, needsFanControlState: true))
        XCTAssertTrue(monitor.samplingDemand.ssd)
    }

    func testClosingAndReopeningPanelPreservesNetworkRateBaseline() async {
        let seconds = OSAllocatedUnfairLock(initialState: UInt64(0))
        let sampler = SystemSampler(probes: .init(
            now: { Date(timeIntervalSinceReferenceDate: Double(seconds.withLock { $0 })) },
            createDynamicStore: { NSObject() }, readPrimaryInterfaceName: { _ in "en0" },
            resolveInterfaceIndex: { _ in 1 },
            readInterfaceBytes: { _ in seconds.withLock { ($0 * 2000, $0 * 500) } }
        ))
        var demand = SamplingDemand.none
        demand.network = true
        await sampler.setPanelVisible(true)
        _ = await sampler.sample(demand: demand)
        for visible in [false, true] {
            seconds.withLock { $0 += 5 }
            await sampler.setPanelVisible(visible)
            let sample = await sampler.sample(demand: demand)
            XCTAssertEqual(sample.network.downloadBytesPerSecond, 2000)
            XCTAssertEqual(sample.network.uploadBytesPerSecond, 500)
        }
    }

    func testManualWithoutDeadlineStillRequestsFreshSafetyFrames() async throws {
        defaults.set(AutomaticRestoreDuration.never.rawValue, forKey: FanPreferenceKey.automaticRestoreDuration)
        let sampler = ScriptedSampler([sample(0), sample(1), sample(2)])
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
        start(sampler)
        monitor.connect(controller)
        try await waitUntil { controller.serviceState == .ready && !controller.fans.isEmpty }
        controller.selectManual()
        try await waitUntil(timeout: 4) { await sampler.requests.filter(\.controlOnly).count >= 2 }
        XCTAssertEqual(monitor.recentHistoryDates.count, 1)
    }

    func testDriveResultTriggersNewThermalFrameOnlyWhenSelectedForControl() async throws {
        FanThermalDemand.set(.init(needsLiveChipTemperature: true, needsLiveSSDTemperature: true, needsFanControlState: true))
        var fresh = sample(0)
        fresh.driveHealth.temperatureCelsius = 45
        var next = sample(1)
        next.didSampleSSD = false
        let sampler = ScriptedSampler([fresh, next])
        start(sampler)
        try await waitUntil { await sampler.requests.count == 2 }
        let requests = await sampler.requests
        XCTAssertEqual(requests.map(\.controlOnly), [false, true])
        XCTAssertFalse(requests[1].forced)
        XCTAssertEqual(monitor.thermalRevision, 1)
        XCTAssertEqual(monitor.thermalHistory.first?.ssd, 45)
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
        // 菜单栏显示温度时每次都实时读取，这里只看告警触发的复查。
        defaults.set(MenuBarValue.fanSpeed.rawValue, forKey: PreferenceKey.menuBarValue)
        var high = sample(0, cpu: 95)
        high.volumes = [VolumeUsage(mountPath: "/", format: nil, totalBytes: 100, availableBytes: 1)]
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
        XCTAssertNil(bucket.gpu)
        XCTAssertEqual(bucket.peak, 80)
        XCTAssertNil(bucket.fanPercent)
        XCTAssertTrue(bucket.fanRPM.isEmpty)
        XCTAssertTrue(bucket.failed.isSuperset(of: ["gpu", "fan"]))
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

    func testSSDLegendKeepsValidReadingAcrossEmptyBucketUntilFailure() async throws {
        var first = sample(0)
        first.driveHealth = DriveHealth(temperatureCelsius: 52, temperatureSource: "NVMe SMART (external)")
        var cached = sample(5)
        cached.driveHealth = first.driveHealth
        cached.didSampleSSD = false
        var failed = sample(10)
        failed.driveHealth = first.driveHealth
        failed.driveHealth.temperatureIsStale = true
        start(ScriptedSampler([first, cached, failed]))
        try await waitUntil { self.monitor.thermalRevision == 1 }
        let section = TemperatureSection(monitor: monitor)
        let name = try XCTUnwrap(section.subviews.firstIndex { ($0 as? NSTextField)?.stringValue == "SSD" })
        let value = try XCTUnwrap(section.subviews.dropFirst(name + 1).first as? NumericLabel)
        let expected = PanelFormat.degrees(52, unit: .current)
        XCTAssertEqual(value.stringValue, expected)
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 2 }
        section.refresh(active: true)
        XCTAssertEqual(value.stringValue, expected)
        XCTAssertNil(monitor.thermalHistory.last?.ssd)
        XCTAssertEqual(monitor.thermalHistory.last?.peak, 45)
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 3 }
        section.refresh(active: true)
        XCTAssertEqual(value.stringValue, "—")
        XCTAssertNil(monitor.thermalHistory.last?.ssd)
    }

    func testUnobservedChipAndStaleDriveDoNotCreateSamplesOrPeaks() async throws {
        var cached = sample(5, cpu: 92)
        cached.didSampleChip = false
        cached.power.gpuTemperatureCelsius = 87
        cached.power.batteryTemperatureCelsius = 54
        cached.driveHealth = DriveHealth(temperatureCelsius: 103, temperatureIsStale: true)
        var skipped = cached
        skipped.date = cached.date.addingTimeInterval(5)
        skipped.driveHealth.temperatureIsStale = false
        skipped.didSampleSSD = false
        start(ScriptedSampler([cached, skipped]))
        try await waitUntil { self.monitor.thermalRevision == 1 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 2 }
        XCTAssertEqual(monitor.thermalHistory.count, 2)
        XCTAssertEqual(monitor.thermalHistory.map(\.failed), [["ssd"], []])
        for point in monitor.thermalHistory {
            XCTAssertNil(point.cpu)
            XCTAssertNil(point.gpu)
            XCTAssertNil(point.battery)
            XCTAssertNil(point.ssd)
            XCTAssertNil(point.peak)
        }
    }

    func testFailedMeasurementClearsEarlierPointInSameBucketButNotRealPeak() async throws {
        var first = sample(0, cpu: 90)
        first.driveHealth.temperatureCelsius = 42
        var failed = sample(1, cpu: nil)
        failed.driveHealth = DriveHealth(temperatureCelsius: 42, temperatureIsStale: true)
        start(ScriptedSampler([first, failed]))
        try await waitUntil { self.monitor.thermalRevision == 1 }
        monitor.refresh()
        try await waitUntil { self.monitor.thermalRevision == 2 }
        let bucket = try XCTUnwrap(monitor.thermalHistory.last)
        XCTAssertNil(bucket.cpu)
        XCTAssertNil(bucket.ssd)
        XCTAssertEqual(bucket.peak, 90)
    }

    func testCachedSourceStampCannotEnterNewThermalBucket() async throws {
        let stamp = SampleStamp(epoch: 1, sampleID: 2, capturedAt: 103)
        let previous = SampleStamp(epoch: 1, sampleID: 1, capturedAt: 100)
        var mixed = sample(5, cpu: 85)
        mixed.power.batteryTemperatureCelsius = 42
        mixed.driveHealth.temperatureCelsius = 65
        mixed.thermalFrame = ThermalFrame(
            stamp: stamp,
            cpu: .single(source: "SMC", name: "CPU", value: 85, stamp: previous),
            ssd: .single(source: "SMART", name: "SSD", value: 65, stamp: stamp, quality: .stale)
        )
        start(ScriptedSampler([mixed]))
        try await waitUntil { self.monitor.thermalRevision == 1 }
        let point = try XCTUnwrap(monitor.thermalHistory.last)
        XCTAssertNil(point.cpu)
        XCTAssertNil(point.battery)
        XCTAssertNil(point.ssd)
        XCTAssertNil(point.peak)
    }

    func testHistorySavedByOneFourZeroSurvivesTheUpgrade() throws {
        // 1.5.0 读到 1.4.0 存的样本数组就整份丢掉，升级的人丢了最近一小时曲线
        let date = Date().addingTimeInterval(-60).timeIntervalSinceReferenceDate
        let saved = #"[{"date":\#(date),"cpu":61.5,"gpu":48,"fanRPM":[2150,2300],"peak":61.5,"fanPercent":30}]"#
        try Data(saved.utf8).write(to: historyURL)
        start(ScriptedSampler([sample(0)]))
        let restored = try XCTUnwrap(monitor.thermalHistory.first)
        XCTAssertEqual(restored.cpu, 61.5)
        XCTAssertEqual(restored.gpu, 48)
        XCTAssertEqual(restored.fanRPM, [2150, 2300])
        XCTAssertEqual(restored.fanPercent, 30)
        XCTAssertTrue(restored.failed.isEmpty)
    }

    func testFailedSaveLeavesSameRevisionDirtyForRetry() async throws {
        let directory = historyURL!
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory)
        historyURL = directory.appendingPathComponent("history.json")
        start(ScriptedSampler([sample(0)]))
        try await waitUntil { self.monitor.thermalRevision == 1 }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL.path))
        try FileManager.default.removeItem(at: directory)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))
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
        func observed(_ id: UInt64, epoch: UInt64) -> SystemSnapshot {
            var reading = sample(Double(id))
            let stamp = SampleStamp(epoch: epoch, sampleID: id, capturedAt: now)
            reading.sampledAt = now
            reading.thermalFrame = ThermalFrame(
                stamp: stamp, cpu: .single(source: "SMC", name: "CPU", value: 45, stamp: stamp), pressure: .nominal
            )
            reading.thermalPressure = .nominal
            return reading
        }
        let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults,
                                       clock: { now }, sleep: { delay in
            switch delay {
            case 2: await wakeDelay.wait()
            case 30, 28:
                timeoutCount += 1
                await (timeoutCount == 1 ? oldDeadline : newDeadline).wait()
            case 20:
                waitingForExtension = true
                await extensionDelay.wait()
            default: XCTFail("意外的等待时长 \(delay)")
            }
        })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: observed(1, epoch: 0))
        controller.selectPreset(.builtIn(.balanced))
        controller.update(with: observed(2, epoch: 0))
        try await waitUntil { timeoutCount == 1 && !controller.isApplying }
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.full))
        controller.update(with: observed(3, epoch: 1))
        now += 2
        wakeDelay.open()
        oldDeadline.open()
        try await waitUntil { self.helper.writes.count == 2 && timeoutCount == 2 && !controller.isApplying }
        // 只补热压力维持 10 秒安全租约，芯片温度仍按各自的 30 秒期限交还。
        func tick(_ time: TimeInterval, withTemperature: Bool = false) async throws {
            now = time
            var reading = observed(UInt64(time), epoch: 1)
            if !withTemperature {
                reading.thermalFrame?.cpu = nil
                reading.power.cpuTemperatureCelsius = nil
            }
            let count = helper.renewals.count
            controller.update(with: reading)
            try await waitUntil { self.helper.renewals.count == count + 1 }
        }
        for time in [105.0, 110, 115] { try await tick(time) }
        try await tick(120, withTemperature: true)
        try await tick(125)
        try await tick(130)
        newDeadline.open()
        try await waitUntil { waitingForExtension }
        XCTAssertEqual(helper.restores, 0)
        for time in [135.0, 140, 145] { try await tick(time) }
        now = 150
        extensionDelay.open()
        try await waitUntil { self.helper.restores == 1 && !controller.isApplying }
        XCTAssertEqual(controller.activeMode, .automatic)
        XCTAssertNotNil(controller.lastError)
    }

    func testHistoryReloadDropsExpiredSamplesAndRecoversFromCorruptJSON() async throws {
        let now = Date()
        let saved = [SystemMonitor.ThermalSample(date: now.addingTimeInterval(-3700), cpu: 98, fanRPM: []),
                     SystemMonitor.ThermalSample(date: now.addingTimeInterval(-90), cpu: 42, fanRPM: [1600])]
        let archive = SystemMonitor.ThermalArchive(version: 1, revision: 1, samples: saved)
        try JSONEncoder().encode(archive).write(to: historyURL)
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
        let archive = SystemMonitor.ThermalArchive(version: 1, revision: 1, samples: saved)
        try JSONEncoder().encode(archive).write(to: historyURL)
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
        let saved = try JSONDecoder().decode(SystemMonitor.ThermalArchive.self, from: Data(contentsOf: historyURL))
        XCTAssertEqual(saved.version, 1)
        XCTAssertEqual(saved.revision, 2)
        XCTAssertEqual(saved.samples.count, 2)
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

    func testGPUSparklineFillsSixtySecondsWithAStableStep() async throws {
        // 采样间隔有抖动，60 秒窗口里时而多一个点、时而少一个点；格宽跟着变，滑动时整条线就会往回缩一下。
        // 点数曾写死 60 个，采样间隔不是 1 秒时曲线只占一部分宽度
        let samples = ((0...12).map { Double($0 * 5) } + [66]).map { seconds -> SystemSnapshot in
            var snapshot = self.sample(seconds)
            snapshot.gpu.utilizationPercent = seconds
            return snapshot
        }
        start(ScriptedSampler(samples))
        let sparkline = HistorySparkline(id: .gpu, frame: NSRect(x: 0, y: 0, width: 550, height: 40))
        let tip = ChartTooltipView(frame: .zero)
        var steps: [Int: CGFloat] = [:]
        for (index, snapshot) in samples.enumerated() {
            if index > 0 { monitor.refresh() }
            try await waitUntil { self.monitor.gpuHistoryDates.last == snapshot.date }
            sparkline.update(monitor: monitor, cursor: nil, active: false, tip: tip)
            steps[monitor.gpuHistory.count] = sparkline.step
        }
        XCTAssertEqual(monitor.samplingInterval, 5)
        XCTAssertNotNil(steps[13])
        XCTAssertEqual(steps[13], steps[12], "点数时而 12 时而 13，格宽不能跟着变")
        XCTAssertEqual(sparkline.index(at: .zero), 0, "满一分钟后曲线要从最左边画起")
    }
}
