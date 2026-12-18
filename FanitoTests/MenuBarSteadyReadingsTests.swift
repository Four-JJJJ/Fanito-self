import AppKit
import XCTest
@testable import Fanito

private actor IdleSampler: SnapshotSampler {
    func setPanelVisible(_ isVisible: Bool) {}
    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool
    ) async -> SystemSnapshot { await SystemSnapshot() }
}

@MainActor
final class MenuBarSteadyReadingsTests: XCTestCase {
    private let suite = "com.seaony.FanitoTests.menuBarSteady"
    private var defaults: UserDefaults!
    private var monitor: SystemMonitor!

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        monitor = SystemMonitor(sampler: IdleSampler(), defaults: defaults, historyURL: nil,
                                alertMonitor: AlertMonitor(defaults: defaults) { _ in XCTFail("不应发送通知") })
    }

    override func tearDown() async throws {
        monitor.stop()
        monitor = nil
        defaults.removePersistentDomain(forName: suite)
    }

    private func sample(at time: TimeInterval) -> SystemSnapshot {
        var snapshot = SystemSnapshot()
        snapshot.sampledAt = time
        return snapshot
    }

    /// 每 0.5 秒送一个 CPU 采样，记下每一步菜单栏会显示的读数。
    private func cpuReadings(_ values: [Double]) -> [String] {
        var steady = MenuBarSteadyReadings()
        return values.enumerated().map { index, value in
            var snapshot = sample(at: Double(index) * 0.5)
            snapshot.cpu.total = value
            return PanelFormat.percent(steady.stabilized(snapshot).cpu.total)
        }
    }

    private func cpuItem(_ snapshot: SystemSnapshot) -> MenuBarStrip.Item {
        MenuBarStrip.Item(.cpu, style: .value, fanValue: .fastest, monitor: monitor, language: .english, snapshot: snapshot)
    }

    func testCPUReadingFollowsFiveSecondAverageInsteadOfEverySample() {
        let readings = cpuReadings(Array(repeating: [7.0, 13.0], count: 20).flatMap { $0 })
        XCTAssertEqual(readings.first, "7%")
        XCTAssertTrue(readings.dropFirst().prefix(9).allSatisfy { $0 == "7%" })
        XCTAssertEqual(Set(readings.dropFirst(10)), ["10%"])
    }

    func testSameSnapshotFedTwiceCountsOnce() {
        let values = Array(repeating: [7.0, 13.0], count: 20).flatMap { $0 }
        var steady = MenuBarSteadyReadings()
        let twice = values.enumerated().map { index, value -> String in
            var snapshot = sample(at: Double(index) * 0.5)
            snapshot.cpu.total = value
            _ = steady.stabilized(snapshot)
            return PanelFormat.percent(steady.stabilized(snapshot).cpu.total)
        }
        XCTAssertEqual(twice, cpuReadings(values))
    }

    func testReadingWithinDeadbandStaysAndBeyondItUpdates() {
        var steady = MenuBarSteadyReadings()
        func feed(_ rpm: Double, at index: Int) -> Double {
            var snapshot = sample(at: Double(index) * 0.5)
            snapshot.power.fans = [FanUsage(index: 0, name: "F", revolutionsPerMinute: rpm)]
            return steady.stabilized(snapshot).power.fans[0].revolutionsPerMinute
        }
        XCTAssertEqual(feed(2150, at: 0), 2150)
        // 整个窗口都在 2165，和已显示的 2150 差不到 20 转，不动。
        for index in 1...10 { XCTAssertEqual(feed(2165, at: index), 2150) }
        for index in 11...19 { XCTAssertEqual(feed(2200, at: index), 2150) }
        XCTAssertEqual(feed(2200, at: 20), 2200)
    }

    func testTemperatureMovesOnlyByWholeDegrees() {
        var steady = MenuBarSteadyReadings()
        func feed(_ degrees: Double, at index: Int) -> Double? {
            var snapshot = sample(at: Double(index) * 0.5)
            snapshot.power.cpuTemperatureCelsius = degrees
            return steady.stabilized(snapshot).power.cpuTemperatureCelsius
        }
        XCTAssertEqual(feed(45, at: 0), 45)
        for index in 1...10 { XCTAssertEqual(feed(45.6, at: index), 45) }
        for index in 11...19 { XCTAssertEqual(feed(46.2, at: index), 45) }
        XCTAssertEqual(try XCTUnwrap(feed(46.2, at: 20)), 46.2, accuracy: 0.001)
    }

    func testRatesIgnoreIdleTrickleAndUseRelativeDeadband() {
        var steady = MenuBarSteadyReadings()
        func feed(_ rate: Double, at index: Int) -> Double {
            var snapshot = sample(at: Double(index) * 0.5)
            snapshot.network = NetworkUsage(downloadBytesPerSecond: rate, isAvailable: true)
            return steady.stabilized(snapshot).network.downloadBytesPerSecond
        }
        XCTAssertEqual(feed(0, at: 0), 0)
        for index in 1...10 { XCTAssertEqual(feed(300, at: index), 0) }
        for index in 11...19 { XCTAssertEqual(feed(5_000, at: index), 0) }
        XCTAssertEqual(feed(5_000, at: 20), 5_000)
        // 已显示 2 MB/s 时，差不到一成不动，超过一成才更新。
        for index in 21...40 { _ = feed(2_000_000, at: index) }
        XCTAssertEqual(feed(2_000_000, at: 40), 2_000_000)
        for index in 41...50 { XCTAssertEqual(feed(2_150_000, at: index), 2_000_000) }
        for index in 51...59 { XCTAssertEqual(feed(2_300_000, at: index), 2_000_000) }
        XCTAssertEqual(feed(2_300_000, at: 60), 2_300_000)
    }

    func testMissingReadingShowsDashImmediatelyAndNextReadingDoesNotWait() {
        var steady = MenuBarSteadyReadings()
        var first = sample(at: 0)
        first.cpu.total = 25
        XCTAssertEqual(cpuItem(steady.stabilized(first)).value, "25%")

        var gap = sample(at: 0.5)
        gap.didSampleCPU = false
        XCTAssertEqual(cpuItem(steady.stabilized(gap)).value, "—")

        var next = sample(at: 1)
        next.cpu.total = 61
        XCTAssertEqual(cpuItem(steady.stabilized(next)).value, "61%")
    }

    func testMenuWidthStaysTheSameWhenDigitCountChanges() throws {
        func width(cpu: Double, watts: Double?, degrees: Double?, rpm: Double?) throws -> CGFloat {
            var snapshot = SystemSnapshot()
            snapshot.cpu.total = cpu
            snapshot.power.systemLoadWatts = watts
            snapshot.power.cpuTemperatureCelsius = degrees
            snapshot.power.fans = rpm.map { [FanUsage(index: 0, name: "F", revolutionsPerMinute: $0)] } ?? []
            let items = [MenuBarStrip.Item(.cpu, style: .graphValue, fanValue: .fastest, monitor: monitor,
                                           language: .english, snapshot: snapshot),
                         MenuBarStrip.Item(.power, style: .iconValue, fanValue: .fastest, monitor: monitor,
                                           language: .english, snapshot: snapshot),
                         MenuBarStrip.Item(.temperature, style: .value, fanValue: .fastest, monitor: monitor,
                                           language: .english, snapshot: snapshot),
                         MenuBarStrip.Item(.fanSpeed, style: .value, fanValue: .fastest, monitor: monitor,
                                           language: .english, snapshot: snapshot)]
            let strip = MenuBarStrip(items: items, playsFan: false)
            return try XCTUnwrap(strip.image?.size.width)
        }
        let short = try width(cpu: 7, watts: 9, degrees: 45, rpm: 2150)
        XCTAssertEqual(short, try width(cpu: 12, watts: 48, degrees: 99, rpm: 2153))
    }
}
