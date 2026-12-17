import UserNotifications
import XCTest
@testable import Fanito

@MainActor
final class AlertMonitorTests: XCTestCase {
    private let suite = "com.seaony.FanitoTests.alerts"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: PreferenceKey.notificationAlerts)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testRaisingOneThresholdRestartsOnlyItsSustainWindow() {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        var snapshot = SystemSnapshot()
        snapshot.cpu.total = 90
        snapshot.power.cpuTemperatureCelsius = 89
        monitor.check(snapshot, now: 0)
        monitor.check(snapshot, now: 29)
        defaults.set(95, forKey: PreferenceKey.cpuAlertThreshold)
        snapshot.cpu.total = 96
        monitor.check(snapshot, now: 30)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.hasPrefix("fanito.temperature.") == true)
        monitor.check(snapshot, now: 60)
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.last?.hasPrefix("fanito.cpu.") == true)
    }

    func testDefaultLimitsRequireThirtySecondsAndIgnoreGPUAndExternalVolumes() {
        var requests: [UNNotificationRequest] = []
        let monitor = AlertMonitor(defaults: defaults) { requests.append($0) }
        var sample = SystemSnapshot()
        sample.cpu.total = 84.99
        sample.memory = MemoryUsage(totalBytes: 1000, usedBytes: 899)
        sample.power.cpuTemperatureCelsius = 79.99
        sample.power.gpuTemperatureCelsius = 95
        sample.volumes = [
            VolumeUsage(mountPath: "/Volumes/USB", format: nil, totalBytes: 100, availableBytes: 0),
            VolumeUsage(mountPath: "/", format: nil, totalBytes: 1000, availableBytes: 101),
        ]
        monitor.check(sample, now: 0)
        monitor.check(sample, now: 30)
        XCTAssertTrue(requests.isEmpty)

        sample.cpu.total = 85
        sample.memory.usedBytes = 900
        sample.power.cpuTemperatureCelsius = 80
        sample.volumes[1] = VolumeUsage(mountPath: "/", format: nil, totalBytes: 1000, availableBytes: 100)
        monitor.check(sample, now: 31)
        monitor.check(sample, now: 60.99)
        XCTAssertTrue(requests.isEmpty)
        monitor.check(sample, now: 61)
        XCTAssertEqual(requests.count, 4)
        for id in ["cpu", "memory", "temperature", "disk"] {
            XCTAssertTrue(requests.contains { $0.identifier.hasPrefix("fanito.\(id).") }, id)
        }
        XCTAssertTrue(requests.allSatisfy { $0.content.sound != nil })
    }

    func testUserLimitsAndMutedSoundApplyToEachMetric() {
        defaults.set(55, forKey: PreferenceKey.cpuAlertThreshold)
        defaults.set(60, forKey: PreferenceKey.memoryAlertThreshold)
        defaults.set(65, forKey: PreferenceKey.temperatureAlertThreshold)
        defaults.set(70, forKey: PreferenceKey.diskAlertThreshold)
        defaults.set(false, forKey: PreferenceKey.alertSounds)
        var requests: [UNNotificationRequest] = []
        let monitor = AlertMonitor(defaults: defaults) { requests.append($0) }
        var sample = SystemSnapshot()
        sample.cpu.total = 55
        sample.memory = MemoryUsage(totalBytes: 100, usedBytes: 60)
        sample.power.cpuTemperatureCelsius = 67.9
        sample.volumes = [VolumeUsage(mountPath: "/", format: nil, totalBytes: 100, availableBytes: 30)]
        monitor.check(sample, now: 10)
        monitor.check(sample, now: 40)
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(requests.allSatisfy { $0.content.sound == nil })
        for (id, limit) in [("cpu", "55%"), ("memory", "60%"), ("temperature", "65°C"), ("disk", "70%")] {
            let request = requests.first { $0.identifier.hasPrefix("fanito.\(id).") }
            XCTAssertTrue(request?.content.body.contains(limit) == true, id)
        }
        XCTAssertTrue(requests.contains { $0.content.body.contains("68°C") })
    }

    func testTemperatureUnitChangeKeepsCelsiusThresholdAndSustainWindow() {
        defaults.set(85, forKey: PreferenceKey.temperatureAlertThreshold)
        var requests: [UNNotificationRequest] = []
        let monitor = AlertMonitor(defaults: defaults) { requests.append($0) }
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 85
        monitor.checkTemperature(sample, now: 0)
        defaults.set(TemperatureUnit.fahrenheit.rawValue, forKey: PreferenceKey.temperatureUnit)
        sample.power.cpuTemperatureCelsius = 87.7
        monitor.checkTemperature(sample, now: 30)
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests.first?.content.body.contains("190°F") == true)
        XCTAssertTrue(requests.first?.content.body.contains("185°F") == true)
        XCTAssertEqual(defaults.double(forKey: PreferenceKey.temperatureAlertThreshold), 85)

        defaults.set(TemperatureUnit.celsius.rawValue, forKey: PreferenceKey.temperatureUnit)
        monitor.checkTemperature(sample, now: 31)
        monitor.checkTemperature(sample, now: 61)
        XCTAssertEqual(requests.count, 1)
    }

    func testDisablingAndReenablingStartsNewSustainInterval() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 90
        sample.cpu.total = 99
        monitor.check(sample, now: 0)
        XCTAssertTrue(monitor.needsTemperatureRefresh)
        defaults.set(false, forKey: PreferenceKey.notificationAlerts)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
        monitor.check(sample, now: 30)
        monitor.checkTemperature(sample, now: 60)
        XCTAssertTrue(notifications.isEmpty)
        defaults.set(true, forKey: PreferenceKey.notificationAlerts)
        monitor.check(sample, now: 61)
        monitor.check(sample, now: 90)
        XCTAssertTrue(notifications.isEmpty)
        monitor.check(sample, now: 91)
        XCTAssertEqual(notifications.count, 2)
    }

    func testRecoveryRearmsOnlyTheMetricThatDroppedBelowThreshold() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.cpu.total = 99
        sample.memory = MemoryUsage(totalBytes: 100, usedBytes: 95)
        monitor.check(sample, now: 0)
        monitor.check(sample, now: 30)
        monitor.check(sample, now: 330)
        XCTAssertEqual(notifications.count, 2)
        // 轻微回落和短暂大幅回落都不重新武装。
        sample.cpu.total = 84
        monitor.check(sample, now: 331)
        monitor.check(sample, now: 362)
        sample.cpu.total = 85
        monitor.check(sample, now: 363)
        monitor.check(sample, now: 393)
        XCTAssertEqual(notifications.count, 2)
        sample.cpu.total = 82
        monitor.check(sample, now: 394)
        monitor.check(sample, now: 423)
        sample.cpu.total = 85
        monitor.check(sample, now: 424)
        monitor.check(sample, now: 454)
        XCTAssertEqual(notifications.count, 2)
        sample.cpu.total = 82
        monitor.check(sample, now: 455)
        monitor.check(sample, now: 485)
        sample.cpu.total = 85
        monitor.check(sample, now: 486)
        monitor.check(sample, now: 515)
        XCTAssertEqual(notifications.count, 2)
        monitor.check(sample, now: 516)
        XCTAssertEqual(notifications.count, 3)
        XCTAssertTrue(notifications.last?.hasPrefix("fanito.cpu.") == true)
    }

    func testCachedReadingsCannotConfirmAnAlert() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.didSampleChip = true
        sample.didSampleVolume = true
        sample.power.cpuTemperatureCelsius = 85
        sample.volumes = [VolumeUsage(mountPath: "/", format: nil, totalBytes: 100, availableBytes: 5)]
        monitor.check(sample, now: 100)
        XCTAssertTrue(monitor.needsTemperatureRefresh)
        XCTAssertTrue(monitor.needsVolumeRefresh)
        sample.didSampleChip = false
        sample.didSampleVolume = false
        for second in stride(from: 102, through: 130, by: 2) {
            monitor.check(sample, now: Double(second))
        }
        XCTAssertTrue(notifications.isEmpty)
        sample.didSampleChip = true
        sample.didSampleVolume = true
        sample.power.cpuTemperatureCelsius = 60
        monitor.check(sample, now: 132)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertTrue(notifications.last?.hasPrefix("fanito.disk.") == true)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
        XCTAssertFalse(monitor.needsVolumeRefresh)
    }

    func testSleepAndLostReadingRestartSustainInterval() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.didSampleChip = true
        sample.power.cpuTemperatureCelsius = 80
        monitor.check(sample, now: 100)
        monitor.resetAfterSleep()
        XCTAssertFalse(monitor.needsTemperatureRefresh)
        monitor.check(sample, now: 131)
        sample.power.cpuTemperatureCelsius = nil
        monitor.check(sample, now: 140)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
        sample.power.cpuTemperatureCelsius = 80
        monitor.check(sample, now: 161)
        monitor.check(sample, now: 190)
        XCTAssertTrue(notifications.isEmpty)
        monitor.check(sample, now: 191)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
    }

    func testRepeatUsesElapsedTimeAndFreshReadings() {
        defaults.set(true, forKey: PreferenceKey.repeatAlerts)
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.didSampleChip = true
        sample.power.cpuTemperatureCelsius = 85
        monitor.check(sample, now: 100)
        monitor.check(sample, now: 130)
        monitor.check(sample, now: 429)
        sample.didSampleChip = false
        monitor.check(sample, now: 430)
        XCTAssertEqual(notifications.count, 1)
        sample.didSampleChip = true
        monitor.check(sample, now: 430)
        XCTAssertEqual(notifications.count, 2)
        XCTAssertEqual(notifications.first, notifications.last)
    }

    func testTemperatureOnlyRefreshDoesNotReuseCPUOrDisk() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.cpu.total = 95
        sample.volumes = [VolumeUsage(mountPath: "/", format: nil, totalBytes: 100, availableBytes: 5)]
        sample.power.cpuTemperatureCelsius = 85
        monitor.check(sample, now: 100)
        monitor.checkTemperature(sample, now: 130)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertTrue(notifications.first?.hasPrefix("fanito.temperature.") == true)
    }

    func testEqualFahrenheitReadingAndLimitUseTheSameRounding() throws {
        defaults.set(82, forKey: PreferenceKey.temperatureAlertThreshold)
        defaults.set(TemperatureUnit.fahrenheit.rawValue, forKey: PreferenceKey.temperatureUnit)
        var sent: [UNNotificationRequest] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0) }
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 82
        monitor.checkTemperature(sample, now: 0)
        monitor.checkTemperature(sample, now: 30)
        let body = try XCTUnwrap(sent.first?.content.body)
        XCTAssertEqual(body.components(separatedBy: "180°F").count, 3)
        XCTAssertFalse(body.contains("179°F"))
    }

    func testStaleAndReplayedSamplesCannotConfirmAnAlert() {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.cpu.total = 91
        sample.sampledAt = 0
        monitor.evaluate(sample, now: 0)
        monitor.evaluate(sample, now: 30)
        sample.sampledAt = 30
        monitor.evaluate(sample, now: 60)
        XCTAssertTrue(sent.isEmpty)
        monitor.check(sample, now: 61)
        monitor.check(sample, now: 90)
        XCTAssertTrue(sent.isEmpty)
        monitor.check(sample, now: 91)
        XCTAssertEqual(sent.count, 1)
    }

    func testMissingTemperatureDoesNotRearmNotifiedMetric() {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 90
        monitor.check(sample, now: 0)
        monitor.check(sample, now: 30)
        sample.power.cpuTemperatureCelsius = nil
        monitor.check(sample, now: 40)
        sample.power.cpuTemperatureCelsius = 90
        monitor.check(sample, now: 41)
        monitor.check(sample, now: 71)
        XCTAssertEqual(sent.count, 1)
    }

    func testUnavailableCPUIsNotEvidenceOfRecovery() {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.cpu.total = 90
        monitor.check(sample, now: 0)
        monitor.check(sample, now: 30)
        sample.cpu.total = 0
        sample.cpu.isAvailable = false
        monitor.check(sample, now: 31)
        monitor.check(sample, now: 61)
        sample.cpu.total = 90
        sample.cpu.isAvailable = true
        monitor.check(sample, now: 62)
        monitor.check(sample, now: 92)
        XCTAssertEqual(sent.count, 1)
    }

    func testMemoryUsesBytesNotPressure() {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.memory = MemoryUsage(totalBytes: 100, usedBytes: 60, pressure: .critical)
        monitor.check(sample, now: 0)
        monitor.check(sample, now: 30)
        XCTAssertTrue(sent.isEmpty)
        sample.memory = MemoryUsage(totalBytes: 100, usedBytes: 95, pressure: .normal)
        monitor.check(sample, now: 31)
        monitor.check(sample, now: 61)
        XCTAssertEqual(sent, ["fanito.memory.threshold"])
    }

    func testFailedSubmissionDoesNotSpendRepeatQuotaOrDuplicatePendingRequest() {
        defaults.set(true, forKey: PreferenceKey.repeatAlerts)
        var replies: [@MainActor (Bool) -> Void] = []
        let monitor = AlertMonitor(defaults: defaults, submit: { _, reply in replies.append(reply) })
        var sample = SystemSnapshot()
        sample.cpu.total = 90
        monitor.check(sample, now: 0)
        monitor.check(sample, now: 30)
        monitor.check(sample, now: 31)
        XCTAssertEqual(replies.count, 1)
        replies.last?(false)
        monitor.check(sample, now: 32)
        XCTAssertEqual(replies.count, 2)
        replies.last?(true)
        monitor.check(sample, now: 331)
        XCTAssertEqual(replies.count, 2)
        monitor.check(sample, now: 332)
        XCTAssertEqual(replies.count, 3)
        replies.last?(false)
        monitor.check(sample, now: 333)
        XCTAssertEqual(replies.count, 4)
    }

    func testLateDeliveryCannotOverrideSleepReset() {
        var replies: [@MainActor (Bool) -> Void] = []
        let monitor = AlertMonitor(defaults: defaults, submit: { _, reply in replies.append(reply) })
        var sample = SystemSnapshot()
        sample.cpu.total = 90
        monitor.check(sample, now: 0)
        monitor.check(sample, now: 30)
        monitor.resetAfterSleep()
        monitor.check(sample, now: 31)
        replies.first?(true)
        monitor.check(sample, now: 61)
        XCTAssertEqual(replies.count, 2)
    }

    func testSkippedCPUAndMemoryDoNotConfirmButFailedSamplesInterrupt() {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.cpu.total = 91
        sample.memory = MemoryUsage(totalBytes: 100, usedBytes: 96)
        monitor.check(sample, now: 0)
        sample.didSampleCPU = false
        sample.didSampleMemory = false
        monitor.check(sample, now: 30)
        XCTAssertTrue(sent.isEmpty)
        sample.didSampleCPU = true
        sample.didSampleMemory = true
        sample.cpu.total = .infinity
        sample.memory = MemoryUsage()
        monitor.check(sample, now: 31)
        sample.cpu.total = 91
        sample.memory = MemoryUsage(totalBytes: 100, usedBytes: 96)
        monitor.check(sample, now: 32)
        XCTAssertTrue(sent.isEmpty)
        monitor.check(sample, now: 62)
        XCTAssertEqual(sent.count, 2)
    }

    func testFanFaultBypassesThresholdDelayAndRespectsMutedSound() {
        defaults.set(false, forKey: PreferenceKey.alertSounds)
        defaults.set(false, forKey: PreferenceKey.notificationAlerts)
        var sent: [UNNotificationRequest] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0) }
        monitor.notifyFanFault()
        XCTAssertEqual(sent.map(\.identifier), ["fanito.fan.fault"])
        XCTAssertNil(sent.first?.content.sound)
    }

    func testOnlyDefaultBannerActionOpensPanel() {
        var opens = 0
        AlertMonitor.onOpenPanel = { opens += 1 }
        defer { AlertMonitor.onOpenPanel = nil }
        AlertMonitor.handleAction(UNNotificationDismissActionIdentifier)
        XCTAssertEqual(opens, 0)
        AlertMonitor.handleAction(UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(opens, 1)
    }

    func testTemperatureAlertUsesSourceAgeAndRejectsDuplicateSampleID() throws {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        func feed(_ id: UInt64, sourceTime: Double, now: Double) throws {
            let reading = try XCTUnwrap(TemperatureReading(
                source: "CPU", sensors: [.init(name: "CPU", valueCelsius: 90)],
                stamp: .init(epoch: 1, sampleID: id, capturedAt: sourceTime)
            ))
            var sample = SystemSnapshot()
            sample.thermalFrame = .init(stamp: .init(epoch: 1, sampleID: id, capturedAt: now), cpu: reading)
            sample.power.cpuTemperatureCelsius = 90
            monitor.checkTemperature(sample, now: now)
        }
        try feed(1, sourceTime: 0, now: 0)
        try feed(1, sourceTime: 30, now: 30)
        try feed(2, sourceTime: 3, now: 31)
        XCTAssertTrue(sent.isEmpty)
        try feed(3, sourceTime: 32, now: 33)
        try feed(4, sourceTime: 61, now: 63)
        XCTAssertTrue(sent.isEmpty)
        try feed(5, sourceTime: 62, now: 64)
        XCTAssertEqual(sent.count, 1)
    }

    func testPriorWakeTemperatureIsNotFreshInNewEpoch() throws {
        var sent: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { sent.append($0.identifier) }
        for id: UInt64 in [1, 2] {
            let now = Double(id) * 30
            let reading = try XCTUnwrap(TemperatureReading(
                source: "CPU", sensors: [.init(name: "CPU", valueCelsius: 90)],
                stamp: .init(epoch: 1, sampleID: id, capturedAt: now)
            ))
            var sample = SystemSnapshot()
            sample.thermalFrame = .init(stamp: .init(epoch: 2, sampleID: id, capturedAt: now), cpu: reading)
            monitor.checkTemperature(sample, now: now)
        }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
    }

    func testMissingFrameCannotUseDisplayedTemperature() {
        let monitor = AlertMonitor(defaults: defaults) { _ in XCTFail("显示缓存不能触发告警") }
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 90
        monitor.checkTemperature(sample, now: 0)
        XCTAssertTrue(monitor.needsTemperatureRefresh)
        sample.sampledAt = 30
        monitor.evaluateTemperature(sample, now: 30)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
    }
}

private extension AlertMonitor {
    func freshSample(_ sample: SystemSnapshot, at now: TimeInterval) -> SystemSnapshot {
        var fresh = sample
        fresh.sampledAt = now
        if fresh.thermalFrame == nil {
            let stamp = SampleStamp(epoch: 1, sampleID: UInt64(now * 1000), capturedAt: now)
            let cpu = sample.power.cpuTemperatureCelsius.flatMap {
                TemperatureReading.single(source: "Test", name: "CPU", value: $0, stamp: stamp)
            }
            fresh.thermalFrame = .init(stamp: stamp, cpu: cpu)
        }
        return fresh
    }

    func check(_ sample: SystemSnapshot, now: TimeInterval) {
        evaluate(freshSample(sample, at: now), now: now)
    }

    func checkTemperature(_ sample: SystemSnapshot, now: TimeInterval) {
        evaluateTemperature(freshSample(sample, at: now), now: now)
    }
}
