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
        monitor.evaluate(snapshot, now: 0)
        monitor.evaluate(snapshot, now: 29)
        defaults.set(95, forKey: PreferenceKey.cpuAlertThreshold)
        snapshot.cpu.total = 96
        monitor.evaluate(snapshot, now: 30)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.hasPrefix("fanito.temperature.") == true)
        monitor.evaluate(snapshot, now: 60)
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
            VolumeUsage(name: "USB", mountPath: "/Volumes/USB", format: nil, totalBytes: 100, availableBytes: 0),
            VolumeUsage(name: "System", mountPath: "/", format: nil, totalBytes: 1000, availableBytes: 101),
        ]
        monitor.evaluate(sample, now: 0)
        monitor.evaluate(sample, now: 30)
        XCTAssertTrue(requests.isEmpty)

        sample.cpu.total = 85
        sample.memory.usedBytes = 900
        sample.power.cpuTemperatureCelsius = 80
        sample.volumes[1] = VolumeUsage(name: "System", mountPath: "/", format: nil, totalBytes: 1000, availableBytes: 100)
        monitor.evaluate(sample, now: 31)
        monitor.evaluate(sample, now: 60.99)
        XCTAssertTrue(requests.isEmpty)
        monitor.evaluate(sample, now: 61)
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
        sample.volumes = [VolumeUsage(name: "System", mountPath: "/", format: nil, totalBytes: 100, availableBytes: 30)]
        monitor.evaluate(sample, now: 10)
        monitor.evaluate(sample, now: 40)
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(requests.allSatisfy { $0.content.sound == nil })
        for (id, limit) in [("cpu", "55%"), ("memory", "60%"), ("temperature", "65°C"), ("disk", "70%")] {
            let request = requests.first { $0.identifier.hasPrefix("fanito.\(id).") }
            XCTAssertTrue(request?.content.body.contains(limit) == true, id)
        }
        XCTAssertTrue(requests.contains { $0.content.body.contains("67°C") })
    }

    func testTemperatureUnitChangeKeepsCelsiusThresholdAndSustainWindow() {
        defaults.set(85, forKey: PreferenceKey.temperatureAlertThreshold)
        var requests: [UNNotificationRequest] = []
        let monitor = AlertMonitor(defaults: defaults) { requests.append($0) }
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 85
        monitor.evaluateTemperature(sample, now: 0)
        defaults.set(TemperatureUnit.fahrenheit.rawValue, forKey: PreferenceKey.temperatureUnit)
        sample.power.cpuTemperatureCelsius = 87.7
        monitor.evaluateTemperature(sample, now: 30)
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests.first?.content.body.contains("189°F") == true)
        XCTAssertTrue(requests.first?.content.body.contains("185°F") == true)
        XCTAssertEqual(defaults.double(forKey: PreferenceKey.temperatureAlertThreshold), 85)

        defaults.set(TemperatureUnit.celsius.rawValue, forKey: PreferenceKey.temperatureUnit)
        monitor.evaluateTemperature(sample, now: 31)
        monitor.evaluateTemperature(sample, now: 61)
        XCTAssertEqual(requests.count, 1)
    }

    func testDisablingAndReenablingStartsNewSustainInterval() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 90
        sample.cpu.total = 99
        monitor.evaluate(sample, now: 0)
        XCTAssertTrue(monitor.needsTemperatureRefresh)
        defaults.set(false, forKey: PreferenceKey.notificationAlerts)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
        monitor.evaluate(sample, now: 30)
        monitor.evaluateTemperature(sample, now: 60)
        XCTAssertTrue(notifications.isEmpty)
        defaults.set(true, forKey: PreferenceKey.notificationAlerts)
        monitor.evaluate(sample, now: 61)
        monitor.evaluate(sample, now: 90)
        XCTAssertTrue(notifications.isEmpty)
        monitor.evaluate(sample, now: 91)
        XCTAssertEqual(notifications.count, 2)
    }

    func testRecoveryRearmsOnlyTheMetricThatDroppedBelowThreshold() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.cpu.total = 99
        sample.memory = MemoryUsage(totalBytes: 100, usedBytes: 95)
        monitor.evaluate(sample, now: 0)
        monitor.evaluate(sample, now: 30)
        monitor.evaluate(sample, now: 330)
        XCTAssertEqual(notifications.count, 2)
        sample.cpu.total = 84
        monitor.evaluate(sample, now: 331)
        sample.cpu.total = 85
        monitor.evaluate(sample, now: 332)
        monitor.evaluate(sample, now: 361)
        XCTAssertEqual(notifications.count, 2)
        monitor.evaluate(sample, now: 362)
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
        sample.volumes = [VolumeUsage(name: "Test", mountPath: "/", format: nil, totalBytes: 100, availableBytes: 5)]
        monitor.evaluate(sample, now: 100)
        XCTAssertTrue(monitor.needsTemperatureRefresh)
        XCTAssertTrue(monitor.needsVolumeRefresh)
        sample.didSampleChip = false
        sample.didSampleVolume = false
        for second in stride(from: 102, through: 130, by: 2) {
            monitor.evaluate(sample, now: Double(second))
        }
        XCTAssertTrue(notifications.isEmpty)
        sample.didSampleChip = true
        sample.didSampleVolume = true
        sample.power.cpuTemperatureCelsius = 60
        monitor.evaluate(sample, now: 132)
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
        monitor.evaluate(sample, now: 100)
        monitor.resetAfterSleep()
        XCTAssertFalse(monitor.needsTemperatureRefresh)
        monitor.evaluate(sample, now: 131)
        sample.power.cpuTemperatureCelsius = nil
        monitor.evaluate(sample, now: 140)
        XCTAssertFalse(monitor.needsTemperatureRefresh)
        sample.power.cpuTemperatureCelsius = 80
        monitor.evaluate(sample, now: 161)
        monitor.evaluate(sample, now: 190)
        XCTAssertTrue(notifications.isEmpty)
        monitor.evaluate(sample, now: 191)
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
        monitor.evaluate(sample, now: 100)
        monitor.evaluate(sample, now: 130)
        monitor.evaluate(sample, now: 429)
        sample.didSampleChip = false
        monitor.evaluate(sample, now: 430)
        XCTAssertEqual(notifications.count, 1)
        sample.didSampleChip = true
        monitor.evaluate(sample, now: 430)
        XCTAssertEqual(notifications.count, 2)
    }

    func testTemperatureOnlyRefreshDoesNotReuseCPUOrDisk() {
        var notifications: [String] = []
        let monitor = AlertMonitor(defaults: defaults) { notifications.append($0.identifier) }
        var sample = SystemSnapshot()
        sample.cpu.total = 95
        sample.volumes = [VolumeUsage(name: "Test", mountPath: "/", format: nil, totalBytes: 100, availableBytes: 5)]
        sample.power.cpuTemperatureCelsius = 85
        monitor.evaluate(sample, now: 100)
        monitor.evaluateTemperature(sample, now: 130)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertTrue(notifications.first?.hasPrefix("fanito.temperature.") == true)
    }
}
