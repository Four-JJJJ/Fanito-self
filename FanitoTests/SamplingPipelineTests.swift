import os
import XCTest
@testable import Fanito

@MainActor
final class SamplingPipelineTests: XCTestCase {
    func testFanValuesAreCheckedBeforeConversionAndLegacyMaskIsUsed() async {
        let values = OSAllocatedUnfairLock(initialState: ["FNum": 1.0, "F0Ac": 2350, "F0Mn": 1200, "F0Mx": 5100,
                                                        "F0Tg": Double.nan, "FS! ": 1])
        let sampler = SystemSampler(probes: .init(readKey: { name in
            if name == "Ftst" { return (.unknown, nil) }
            return values.withLock { keys in
                if let value = keys[name] { return (.present, value) }
                return (.absent, nil)
            }
        }))
        let first = await sampler.sample(forceSlowMetrics: true)
        XCTAssertEqual(first.power.fans.first?.isManual, true)
        XCTAssertEqual(first.power.forceTestCapability, .unknown)
        XCTAssertNil(first.power.fanForceTestSet)
        XCTAssertNil(first.power.fans.first?.targetRPM)
        for invalid in [Double.nan, .infinity, -1, 0.5, 9, 1e100] {
            values.withLock { $0["FNum"] = invalid }
            let sample = await sampler.sample(forceSlowMetrics: true)
            XCTAssertFalse(sample.power.reportedFanCountIsKnown)
            XCTAssertTrue(sample.power.fans.isEmpty)
        }
        values.withLock { $0["FNum"] = 0 }
        let fanless = await sampler.sample(forceSlowMetrics: true)
        XCTAssertTrue(fanless.power.reportedFanCountIsKnown)
        XCTAssertEqual(fanless.power.reportedFanCount, 0)
    }

    func testBatterySentinelsFailClosedButColdBatteryIsValid() {
        for invalid in [Double.nan, .infinity, 0, -1, 32.2, 65_535, 32_767] {
            XCTAssertNil(SensorLimits.batteryCelsius(NSNumber(value: invalid)))
        }
        XCTAssertNil(SensorLimits.batteryCelsius(NSNumber(value: true)))
        XCTAssertEqual(SensorLimits.batteryCelsius(410), 4.1)
        XCTAssertEqual(SensorLimits.batteryCelsius(3250), 32.5)
    }

    func testDriveIdentityAndQualityCannotBeBorrowedByTheNextDevice() async {
        let drive = OSAllocatedUnfairLock(initialState: (Int32(1), UInt64(17)))
        let sampler = SystemSampler(probes: .init(readDrive: {
            drive.withLock { (44, $0.0, $0.1) }
        }))
        let first = await sampler.sample()
        let fresh = first.thermalFrame?.ssd
        XCTAssertEqual(fresh?.deviceID, 17)
        XCTAssertEqual(fresh?.quality, .measured)
        let cached = await sampler.sample()
        XCTAssertFalse(cached.didSampleSSD)
        XCTAssertEqual(cached.thermalFrame?.ssd?.stamp, fresh?.stamp)
        for location: Int32 in [0, 2] {
            drive.withLock { $0 = (location, 29) }
            let changed = await sampler.sample(afterWake: true)
            XCTAssertNotEqual(changed.thermalFrame?.stamp.epoch, fresh?.stamp.epoch)
            XCTAssertEqual(changed.thermalFrame?.ssd?.deviceID, 29)
            XCTAssertEqual(changed.thermalFrame?.ssd?.quality, .displayOnly)
        }
        drive.withLock { $0 = (1, 0) }
        let unidentified = await sampler.sample(afterWake: true)
        XCTAssertNil(unidentified.thermalFrame?.ssd?.deviceID)
        XCTAssertEqual(unidentified.thermalFrame?.ssd?.quality, .displayOnly)
    }

    func testBlockingPeripheralsTimeOutIndependentlyAndCannotRepublishLateData() async {
        let gate = DispatchSemaphore(value: 0)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let sampler = SystemSampler(probes: .init(
            matchGPUServices: { [1] },
            readGPUUtilization: { _ in events.withLock { $0.append("gpu") }; return 39 },
            readDrive: {
                events.withLock { $0.append("drive") }
                _ = gate.wait(timeout: .now() + 3)
                return (55, 1, 11)
            },
            readVolume: { events.withLock { $0.append("volume") }; return [] },
            budget: 0.15
        ))
        let start = ProcessInfo.processInfo.systemUptime
        let sample = await sampler.sample(onThermal: { @MainActor snapshot in
            XCTAssertNotNil(snapshot.thermalFrame)
            events.withLock { $0.append("thermal") }
        })
        gate.signal()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
        XCTAssertEqual(events.withLock { $0.first }, "thermal")
        XCTAssertEqual(Set(events.withLock { $0 }), ["thermal", "drive", "gpu", "volume"])
        XCTAssertEqual(sample.gpu.utilizationPercent, 39)
        XCTAssertNil(sample.thermalFrame?.ssd)
        XCTAssertTrue(sample.didSampleSSD)
        let next = await sampler.sample()
        XCTAssertNil(next.thermalFrame?.ssd)
        XCTAssertFalse(next.didSampleSSD)
    }

    func testSlowLaneBoundsPhysicalWorkAndOnlyRetainsLatestRequest() async {
        let lane = SamplingLane<Int>(label: "test")
        let gate = DispatchSemaphore(value: 0)
        let calls = OSAllocatedUnfairLock(initialState: [Int]())
        let timedOut = await lane.read(budget: 0.1) {
            calls.withLock { $0.append(1) }
            _ = gate.wait(timeout: .now() + 3)
            return 1
        }
        XCTAssertNil(timedOut)
        let second = Task { await lane.read(budget: 1) { calls.withLock { $0.append(2) }; return 2 } }
        let limit = ContinuousClock.now + .seconds(1)
        while !(await lane.hasPendingRequest) {
            guard ContinuousClock.now < limit else {
                gate.signal()
                XCTFail("待执行请求未进入串行队列")
                return
            }
            await Task.yield()
        }
        let third = Task { await lane.read(budget: 1) { calls.withLock { $0.append(3) }; return 3 } }
        let discarded = await second.value
        XCTAssertNil(discarded)
        gate.signal()
        let latest = await third.value
        XCTAssertEqual(latest, 3)
        XCTAssertEqual(calls.withLock { $0 }, [1, 3])
    }

    func testDemandSkipsInvisibleWorkAndSeparatesOfflineFromZeroTraffic() async {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let sampler = SystemSampler(probes: .init(
            createDynamicStore: { NSObject() },
            readPrimaryInterfaceName: { _ in "en4" },
            resolveInterfaceIndex: { _ in 1 },
            readInterfaceBytes: { _ in count.withLock { $0 += 1; return $0 == 3 ? nil : (10, 0) } },
            matchGPUServices: { XCTFail("GPU hidden"); return [] },
            readDrive: { XCTFail("SSD hidden"); return nil },
            readVolume: { XCTFail("volume hidden"); return nil }
        ))
        var demand = SamplingDemand.none
        demand.network = true
        _ = await sampler.sample(demand: demand)
        let zero = await sampler.sample(demand: demand)
        let offline = await sampler.sample(demand: demand)
        XCTAssertTrue(zero.network.isAvailable)
        XCTAssertEqual(zero.network.downloadBytesPerSecond, 0)
        XCTAssertEqual(zero.network.primaryInterfaceName, "en4")
        XCTAssertFalse(offline.network.isAvailable)
        XCTAssertFalse(offline.didSampleChip || offline.didSampleSSD || offline.didSampleVolume)
    }
}

extension SamplingPipelineTests {
    func testClosedPanelStillReadsChipTemperatureEveryFiveSeconds() async {
        // 面板关着曾 60 秒才读一次温度，温度曲线里关着那段变成一分钟一级的台阶
        let old = FanThermalDemand.current
        defer { FanThermalDemand.set(old) }
        FanThermalDemand.set(.init())
        let clock = OSAllocatedUnfairLock(initialState: 42.0)
        let sampler = SystemSampler(probes: .init(now: { Date(timeIntervalSinceReferenceDate: clock.withLock { $0 }) }))
        var demand = SamplingDemand.none
        demand.chip = true
        _ = await sampler.sample(demand: demand)
        clock.withLock { $0 += 6 }
        let next = await sampler.sample(demand: demand)
        XCTAssertTrue(next.didSampleChip)
    }

    func testForcedSSDControlReadUsesNewDeviceWithinNormalRefreshInterval() async {
        let old = FanThermalDemand.current
        defer { FanThermalDemand.set(old) }
        FanThermalDemand.set(.init(needsLiveChipTemperature: true, needsLiveSSDTemperature: true,
                                   needsFanControlState: true))
        let disk = OSAllocatedUnfairLock(initialState: UInt64(201))
        let sampler = SystemSampler(probes: .init(
            now: { Date(timeIntervalSinceReferenceDate: 42) },
            readDrive: { (38, 1, disk.withLock { $0 }) }
        ))
        let initial = await sampler.sample()
        XCTAssertEqual(initial.thermalFrame?.ssd?.deviceID, 201)
        disk.withLock { $0 = 202 }
        let refreshed = await sampler.sample(forceSlowMetrics: true, controlOnly: true)
        XCTAssertTrue(refreshed.didSampleSSD)
        XCTAssertEqual(refreshed.thermalFrame?.ssd?.deviceID, 202)
        XCTAssertNotEqual(initial.thermalFrame?.ssd?.stamp, refreshed.thermalFrame?.ssd?.stamp)
    }

    func testMissingModeReadIsNotEvidenceOfAbsenceAndUnknownIsNotAutomatic() async {
        let sampler = SystemSampler(probes: .init(readKey: { name in
            switch name {
            case "FNum": (.present, 1)
            case "F0Ac": (.present, 2100)
            case "F0md": (.unknown, nil)
            case "F0Md", "FS! ": (.present, 0)
            case "Ftst": (.present, 2)
            case "F0Mn": (.present, 5100)
            case "F0Mx": (.present, 1200)
            default: (.absent, nil)
            }
        }))
        let sample = await sampler.sample(forceSlowMetrics: true)
        XCTAssertEqual(sample.power.fans.count, 1)
        XCTAssertNil(sample.power.fans.first?.isManual)
        XCTAssertNil(sample.power.fans.first?.minimumRPM)
        XCTAssertNil(sample.power.fans.first?.maximumRPM)
        XCTAssertNil(sample.power.fanForceTestSet)
    }
}

extension SamplingPipelineTests {
    func testSlowVolumeCannotPublishItsOlderDriveOverANewerForcedSample() async {
        let old = FanThermalDemand.current
        defer { FanThermalDemand.set(old) }
        FanThermalDemand.set(.init(needsLiveChipTemperature: true, needsLiveSSDTemperature: true,
                                   needsFanControlState: true))
        let volume = DispatchSemaphore(value: 0)
        defer { volume.signal() }
        let disk = OSAllocatedUnfairLock(initialState: UInt64(0))
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        let sampler = SystemSampler(probes: .init(
            now: { Date(timeIntervalSinceReferenceDate: clock.withLock { $0 }) },
            readDrive: { disk.withLock { $0 += 1; return (39, 1, $0) } },
            readVolume: { _ = volume.wait(timeout: .now() + 3); return [] }
        ))
        let first = Task { await sampler.sample(forceSlowMetrics: true) }
        let deadline = ContinuousClock.now + .seconds(1)
        while disk.withLock({ $0 }) == 0 {
            guard ContinuousClock.now < deadline else { XCTFail("未开始读盘"); return }
            await Task.yield()
        }
        clock.withLock { $0 = 5 }
        let current = await sampler.sample(forceSlowMetrics: true, controlOnly: true)
        XCTAssertEqual(current.thermalFrame?.ssd?.deviceID, 2)
        volume.signal()
        _ = await first.value
        let cached = await sampler.sample(controlOnly: true)
        XCTAssertEqual(cached.thermalFrame?.ssd?.deviceID, 2)
    }
}
