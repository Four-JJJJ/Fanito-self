import AppKit
import XCTest
@testable import Fanito

private actor FixedSampler: SnapshotSampler {
    private let snapshot: SystemSnapshot

    init(_ snapshot: SystemSnapshot) { self.snapshot = snapshot }

    func setPanelVisible(_ isVisible: Bool) {}

    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool
    ) async -> SystemSnapshot { snapshot }
}

@MainActor
final class ThrottleFrequencyTests: XCTestCase {
    private let suite = "com.seaony.FanitoTests.throttle"
    private var defaults: UserDefaults!
    private var monitor: SystemMonitor?

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        monitor?.stop()
        monitor = nil
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: - 驻留时间换算频率

    func testSubscriptionReleasesEveryPartialAndCompleteResult() {
        for (hasSubscription, hasChannels) in [(false, false), (true, false), (false, true), (true, true)] {
            weak var handle: NSObject?
            weak var dictionary: CFMutableDictionary?
            autoreleasepool {
                let session = IOReportSession { output in
                    if hasChannels {
                        let channels = CFDictionaryCreateMutable(nil, 0, nil, nil)!
                        dictionary = channels
                        output = .passRetained(channels)
                    }
                    guard hasSubscription else { return nil }
                    let object = NSObject()
                    handle = object
                    return .passRetained(object)
                }
                XCTAssertEqual(session != nil, hasSubscription && hasChannels)
                withExtendedLifetime(session) {
                    if session != nil {
                        XCTAssertNotNil(handle)
                        XCTAssertNotNil(dictionary)
                    }
                }
            }
            XCTAssertNil(handle)
            XCTAssertNil(dictionary)
        }
    }

    func testAverageWeightsActiveStatesAndSkipsIdleStates() throws {
        let result = try XCTUnwrap(CPUFrequencyReader.average(
            states: [("IDLE", 1000), ("DOWN", 50), ("V0P1", 100), ("V1P0", 300)], table: [1000, 2000]
        ))
        XCTAssertEqual(try XCTUnwrap(result.megahertz), 1750, accuracy: 0.001)
        XCTAssertEqual(result.activeResidency, 400)
    }

    func testStateCountMismatchGivesNoFrequency() {
        XCTAssertNil(CPUFrequencyReader.average(states: [("IDLE", 1), ("V0", 5), ("V1", 5), ("V2", 5)], table: [1000, 2000]))
        XCTAssertNil(CPUFrequencyReader.average(states: [("IDLE", 1)], table: []))
    }

    func testFullyIdleIntervalHasNoFrequency() throws {
        let result = try XCTUnwrap(CPUFrequencyReader.average(states: [("IDLE", 900), ("V0", 0), ("V1", 0)], table: [1000, 2000]))
        XCTAssertNil(result.megahertz)
        XCTAssertEqual(result.activeResidency, 0)
    }

    func testFrequencyTableUnitsFollowMagnitude() {
        func table(_ values: [UInt32]) -> Data {
            values.reduce(into: Data()) { data, value in
                for word in [value, 800_000] {
                    withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
                }
            }
        }
        // M1–M3 的表是 Hz，M4 起是 kHz
        XCTAssertEqual(CPUFrequencyReader.megahertz(fromTable: table([1_020_000_000, 4_056_000_000])), [1020, 4056])
        XCTAssertEqual(CPUFrequencyReader.megahertz(fromTable: table([1_020_000, 4_512_000])), [1020, 4512])
        // 末尾不足一项的残片不读
        var ragged = table([2_000_000_000])
        ragged.append(contentsOf: [1, 2, 3])
        XCTAssertEqual(CPUFrequencyReader.megahertz(fromTable: ragged), [2000])
    }

    func testClusterNamesFollowIOReportNaming() {
        let e = UInt8(ascii: "E"), p = UInt8(ascii: "P")
        // M3 Max：4 个能效核在 0 号簇，12 个性能核分在 1、2 号簇
        let cores: [(logicalID: Int, type: UInt8, clusterID: Int)] =
            (0..<4).map { (logicalID: $0, type: e, clusterID: 0) } +
            (4..<10).map { (logicalID: $0, type: p, clusterID: 1) } +
            (10..<16).map { (logicalID: $0, type: p, clusterID: 2) }
        let names = CPUFrequencyReader.clusterNames(cores: cores)
        XCTAssertEqual([0, 3, 4, 9, 10, 15].map { names[$0] }, ["ECPU", "ECPU", "PCPU", "PCPU", "PCPU1", "PCPU1"])
        // 同类簇按 cluster-id 排，不按核心出现的先后
        let shuffled = CPUFrequencyReader.clusterNames(cores: [
            (logicalID: 0, type: p, clusterID: 5), (logicalID: 1, type: p, clusterID: 2),
            (logicalID: 2, type: UInt8(ascii: "M"), clusterID: 7),
        ])
        XCTAssertEqual(shuffled, [0: "PCPU1", 1: "PCPU", 2: "MCPU"])
    }

    func testClustersMissingFromThisRoundDropTheirOldValues() throws {
        let previous: [String: CPUFrequency.Cluster] = [
            "PCPU": .init(megahertz: 4000, maxMegahertz: 4056, activeResidency: 100),
            "PCPU1": .init(megahertz: 2000, maxMegahertz: 4056, activeResidency: 100),
            "ECPU": .init(megahertz: 1500, maxMegahertz: 2568, activeResidency: 100),
        ]
        // 这一轮：PCPU 没读到，PCPU1 正常，ECPU 整段空闲
        let next = CPUFrequencyReader.settle(previous: previous, readings: [
            "PCPU1": .init(megahertz: 2000, maxMegahertz: 4056, activeResidency: 100),
            "ECPU": .init(megahertz: nil, maxMegahertz: 2568, activeResidency: 0),
        ])
        XCTAssertNil(next["PCPU"], "没读到的簇不能带着上一轮的频率和权重")
        XCTAssertEqual(try XCTUnwrap(CPUFrequency(clusters: next).average(of: ["PCPU", "PCPU1"])).megahertz, 2000, accuracy: 0.001)
        XCTAssertEqual(next["ECPU"], .init(megahertz: 1500, maxMegahertz: 2568, activeResidency: 0), "整段空闲沿用上次频率，权重归零")
        XCTAssertTrue(CPUFrequencyReader.settle(previous: [:], readings: ["ECPU": .init(megahertz: nil, maxMegahertz: 2568, activeResidency: 0)]).isEmpty)
    }

    func testClusterAverageWeightsByActivityAndHoldsIdleValues() throws {
        let busy = CPUFrequency(clusters: [
            "PCPU": .init(megahertz: 4000, maxMegahertz: 4056, activeResidency: 300),
            "PCPU1": .init(megahertz: 2000, maxMegahertz: 4056, activeResidency: 100),
            "ECPU": .init(megahertz: 1000, maxMegahertz: 2568, activeResidency: 900),
        ])
        let performance = try XCTUnwrap(busy.average(of: ["PCPU", "PCPU1"]))
        XCTAssertEqual(performance.megahertz, 3500, accuracy: 0.001)
        XCTAssertEqual(performance.maxMegahertz, 4056)
        XCTAssertNil(busy.average(of: ["MCPU"]))
        // 整段空闲时沿用各簇上一次的值求平均
        let idle = CPUFrequency(clusters: [
            "PCPU": .init(megahertz: 3000, maxMegahertz: 4056, activeResidency: 0),
            "PCPU1": .init(megahertz: 2000, maxMegahertz: 4056, activeResidency: 0),
        ])
        XCTAssertEqual(try XCTUnwrap(idle.average(of: ["PCPU", "PCPU1"])).megahertz, 2500, accuracy: 0.001)
    }

    func testFrequencyFormat() {
        XCTAssertEqual(PanelFormat.frequency(2810), "2.81 GHz")
        XCTAssertEqual(PanelFormat.frequency(4056), "4.06 GHz")
        XCTAssertEqual(PanelFormat.frequency(860), "860 MHz")
        XCTAssertEqual(PanelFormat.frequency(999.6), "1.00 GHz")
    }

    func testThermalPressureLevelsAndColors() {
        XCTAssertNil(ThermalPressure(rawValue: -1), "读不到时不显示状态")
        XCTAssertEqual(ThermalPressure(rawValue: 1), .moderate)
        XCTAssertNil(ThermalPressure.nominal.tint)
        XCTAssertEqual(ThermalPressure.moderate.tint, FanitoPalette.warning)
        XCTAssertEqual(ThermalPressure.heavy.tint, FanitoPalette.red)
        XCTAssertEqual(ThermalPressure.sleeping.tint, FanitoPalette.red)
    }

    // MARK: - 面板

    private func makeMonitor(_ snapshot: SystemSnapshot) async throws -> SystemMonitor {
        monitor?.stop()
        let monitor = SystemMonitor(sampler: FixedSampler(snapshot), defaults: defaults, historyURL: nil,
                                    alertMonitor: AlertMonitor(defaults: defaults) { _ in XCTFail("不应发送通知") })
        self.monitor = monitor
        let deadline = ContinuousClock.now + .seconds(1)
        while monitor.snapshot.date != snapshot.date {
            guard ContinuousClock.now < deadline else {
                XCTFail("等待采样超时")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        return monitor
    }

    func testThrottleStatusFitsBeforeRangeButtons() async throws {
        for pressure in [ThermalPressure.nominal, .moderate, .sleeping] {
            var snapshot = SystemSnapshot()
            snapshot.thermalPressure = pressure
            let section = TemperatureSection(monitor: try await makeMonitor(snapshot))
            let expected = pressure == .nominal
                ? [FanitoLocalization.string("No throttling"), FanitoLocalization.string("Normal")]
                : [FanitoLocalization.format("Throttled · %@", pressure.title), FanitoLocalization.string("Throttled")]
            let status = try XCTUnwrap(section.subviews.compactMap { $0 as? NSTextField }
                .first { !$0.isHidden && expected.contains($0.stringValue) }, "\(pressure)")
            let picker = try XCTUnwrap(section.subviews.first { $0 is PanelSegments })
            XCTAssertLessThanOrEqual(status.frame.maxX - 2, picker.frame.minX - 8, "状态文字不能压到时间段按钮")
            XCTAssertEqual(status.textColor, pressure.tint ?? FanitoPalette.foregroundTertiary)
            XCTAssertNotNil(status.toolTip)
        }
    }

    func testNoThrottleStatusWhenPressureIsUnavailable() async throws {
        let section = TemperatureSection(monitor: try await makeMonitor(SystemSnapshot()))
        let texts = ["No throttling", "Normal", "Throttled"].map { FanitoLocalization.string($0) }
        XCTAssertFalse(section.subviews.contains { view in
            (view as? NSTextField).map { !$0.isHidden && texts.contains($0.stringValue) } ?? false
        })
    }

    func testCPUBlockShowsFastestCoresFrequency() async throws {
        var snapshot = SystemSnapshot()
        snapshot.cpu = CPUUsage(total: 96, perCore: Array(repeating: 96, count: 6))
        snapshot.host = HostDetails(
            coreKinds: [0: .efficiency, 1: .efficiency, 2: .performance, 3: .performance, 4: .performance, 5: .performance],
            coreClusters: [0: "ECPU", 1: "ECPU", 2: "PCPU", 3: "PCPU", 4: "PCPU1", 5: "PCPU1"]
        )
        snapshot.cpuFrequency = CPUFrequency(clusters: [
            "ECPU": .init(megahertz: 2400, maxMegahertz: 2568, activeResidency: 100),
            "PCPU": .init(megahertz: 3000, maxMegahertz: 4056, activeResidency: 100),
            "PCPU1": .init(megahertz: 2620, maxMegahertz: 4056, activeResidency: 100),
        ])
        snapshot.thermalPressure = .moderate
        let block = SystemBlockView(id: .cpu, monitor: try await makeMonitor(snapshot))
        block.refresh(active: true)
        XCTAssertEqual(block.accessibilityValue() as? String, "96% · 2.81 GHz", "只算性能核，不混进能效核")

        // 读不到频率（Intel、面板关着、频率表对不上）就只显示占用率
        snapshot.cpuFrequency = nil
        snapshot.date = Date()
        let plain = SystemBlockView(id: .cpu, monitor: try await makeMonitor(snapshot))
        plain.refresh(active: true)
        XCTAssertEqual(plain.accessibilityValue() as? String, "96%")
    }
}
