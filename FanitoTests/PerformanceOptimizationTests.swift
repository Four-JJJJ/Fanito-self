import XCTest
import os
@testable import Fanito

@MainActor
final class PerformanceOptimizationTests: XCTestCase {
    /// 逐字符验证纯数值快路径与 Foundation ByteCountFormatter / ByteCountFormatStyle 完全一致
    func testByteFormattingMatchesFoundation() {
        let samples: [Int64] = [
            0, 1, 500, 999, 1_000, 1_023, 1_024, 1_265, 1_500, 10_000, 99_999,
            999_499, 999_500, 999_999, 1_000_000, 1_023_999, 1_024_000, 1_048_576, 1_265_000,
            10_239_999, 12_450_000, 99_950_000, 123_456_789, 999_500_000,
            1_000_000_000, 1_073_741_824, 1_265_000_000, 3_500_000_000, 9_995_000_000,
            17_500_000_000, 34_359_738_368, 99_950_000_000, 257_000_000_000,
            412_000_000_000, 999_500_000_000, 1_000_000_000_000, 1_265_000_000_000,
            3_996_329_328_640,
        ]

        let fileFormatter = ByteCountFormatter()
        fileFormatter.countStyle = .file
        fileFormatter.isAdaptive = false

        let memoryFormatter = ByteCountFormatter()
        memoryFormatter.countStyle = .memory
        memoryFormatter.isAdaptive = false

        let en = Locale(identifier: "en")
        let zh = Locale(identifier: "zh-Hans")

        for value in samples {
            XCTAssertEqual(
                PanelFormat.capacity(value, style: .file),
                fileFormatter.string(fromByteCount: value),
                "capacity(.file) mismatch for \(value)"
            )
            XCTAssertEqual(
                PanelFormat.capacity(value, style: .memory),
                memoryFormatter.string(fromByteCount: value),
                "capacity(.memory) mismatch for \(value)"
            )

            let expectedMemEn = value.formatted(
                .byteCount(style: .memory, allowedUnits: .all.subtracting(.bytes), spellsOutZero: false).locale(en)
            ).replacingOccurrences(of: "kB", with: "KB")
            XCTAssertEqual(
                FanitoByteFormatting.string(value, style: .memory, locale: en),
                expectedMemEn,
                "byteFormatting(.memory, en) mismatch for \(value)"
            )

            let expectedDecEn = value.formatted(
                .byteCount(style: .decimal, allowedUnits: .all.subtracting(.bytes), spellsOutZero: false).locale(en)
            ).replacingOccurrences(of: "kB", with: "KB")
            XCTAssertEqual(
                FanitoByteFormatting.string(value, style: .decimal, locale: en),
                expectedDecEn,
                "byteFormatting(.decimal, en) mismatch for \(value)"
            )

            let expectedMemZh = value.formatted(
                .byteCount(style: .memory, allowedUnits: .all.subtracting(.bytes), spellsOutZero: false).locale(zh)
            ).replacingOccurrences(of: "kB", with: "KB")
            XCTAssertEqual(
                FanitoByteFormatting.string(value, style: .memory, locale: zh),
                expectedMemZh,
                "byteFormatting(.memory, zh) mismatch for \(value)"
            )
        }
    }

    func testLocalizationTableParity() {
        XCTAssertEqual(FanitoLocalization.string("Temperature", language: .english), "Temperature")
        let zh = FanitoLocalization.string("Temperature", language: .simplifiedChinese)
        XCTAssertFalse(zh.isEmpty)
        XCTAssertNotEqual(zh, "Temperature")
        XCTAssertEqual(FanitoLocalization.string("__nonexistent_key__", language: .simplifiedChinese), "__nonexistent_key__")
    }

    func testSMCFourCCEncoding() {
        XCTAssertEqual(SMCSensorReader.fourCharacterCode("FNum"), 0x464e_756d)
        XCTAssertEqual(SMCSensorReader.fanKeyCode(index: 0, third: UInt8(ascii: "A"), fourth: UInt8(ascii: "c")),
                       SMCSensorReader.fourCharacterCode("F0Ac"))
        XCTAssertEqual(SMCSensorReader.fanKeyCode(index: 1, third: UInt8(ascii: "m"), fourth: UInt8(ascii: "d")),
                       SMCSensorReader.fourCharacterCode("F1md"))
    }

    /// P1-1 回归：电池服务首次查找失败后，下次刷新必须重试并恢复电池温度与功耗
    func testBatteryServiceFailureRecoversOnRetry() async {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let probes = SystemSampler.Probes(
            matchBatteryService: {
                attempts.withLock { count in
                    count += 1
                    return count == 1 ? 0 : 42
                }
            },
            readBatteryTelemetry: { service in
                guard service == 42 else { return nil }
                return PowerUsage(
                    isExternalPowerConnected: true,
                    batteryTemperatureCelsius: 34.5,
                    systemLoadWatts: 18.0
                )
            }
        )
        let sampler = SystemSampler(probes: probes)

        let first = await sampler.sample(forceSlowMetrics: true, livePower: true)
        XCTAssertNil(first.power.batteryTemperatureCelsius)

        let recovered = await sampler.sample(forceSlowMetrics: true, livePower: true)
        XCTAssertEqual(recovered.power.batteryTemperatureCelsius, 34.5)
        XCTAssertEqual(recovered.power.systemLoadWatts, 18.0)
    }

    /// P1-2 回归：GPU 首次枚举失败后能恢复，且后续热插拔接入 eGPU 会被自动发现
    func testGPUServiceFailureRecoversAndDiscoversHotpluggedEGPU() async {
        let state = OSAllocatedUnfairLock(initialState: 0)
        let probes = SystemSampler.Probes(
            matchGPUServices: {
                state.withLock { step in
                    step += 1
                    if step == 1 { return nil }
                    if step == 2 { return [1] }
                    return [1, 2]
                }
            },
            readGPUUtilization: { service in
                service == 1 ? 25.0 : 80.0
            }
        )
        let sampler = SystemSampler(probes: probes)

        let first = await sampler.sample(forceSlowMetrics: true, livePower: false)
        XCTAssertNil(first.gpu.utilizationPercent)

        let second = await sampler.sample(forceSlowMetrics: false, livePower: false)
        XCTAssertEqual(second.gpu.utilizationPercent, 25.0)

        let third = await sampler.sample(forceSlowMetrics: true, livePower: false)
        XCTAssertEqual(third.gpu.utilizationPercent, 80.0)
    }

    /// P1-3 回归：SCDynamicStore 首次创建返回 nil 后，下次刷新能重连成功
    func testDynamicStoreFailureRecoversOnRetry() async {
        let storeAttempts = OSAllocatedUnfairLock(initialState: 0)
        let currentTime = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let rxBytes = OSAllocatedUnfairLock(initialState: UInt64(1_000_000))

        let probes = SystemSampler.Probes(
            now: { currentTime.withLock { $0 } },
            createDynamicStore: {
                storeAttempts.withLock { count in
                    count += 1
                    return count == 1 ? nil : NSObject()
                }
            },
            readPrimaryInterfaceName: { _ in "en0" },
            resolveInterfaceIndex: { _ in 5 },
            readInterfaceBytes: { index in
                guard index == 5 else { return nil }
                return (rxBytes.withLock { $0 }, 0)
            }
        )
        let sampler = SystemSampler(probes: probes)

        let failed = await sampler.sample(forceSlowMetrics: true, livePower: false)
        XCTAssertNil(failed.network.primaryInterfaceName)

        currentTime.withLock { $0 = $0.addingTimeInterval(1) }
        let baseline = await sampler.sample(forceSlowMetrics: true, livePower: false)
        XCTAssertEqual(baseline.network.primaryInterfaceName, "en0")

        currentTime.withLock { $0 = $0.addingTimeInterval(1) }
        rxBytes.withLock { $0 += 500_000 }
        let active = await sampler.sample(forceSlowMetrics: false, livePower: false)
        XCTAssertEqual(active.network.downloadBytesPerSecond, 500_000, accuracy: 1.0)
    }

    /// P1-4 回归：同名主网卡重连换新 ifindex 后应刷新索引并重置基线，不卡死在旧索引
    func testNetworkReconnectedSameNameWithNewIndexRefreshes() async {
        let currentTime = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 2_000))
        let ifIndex = OSAllocatedUnfairLock(initialState: UInt32(12))
        let counters = OSAllocatedUnfairLock(initialState: [UInt32(12): UInt64(10_000_000), UInt32(19): UInt64(1_000)])

        let probes = SystemSampler.Probes(
            now: { currentTime.withLock { $0 } },
            createDynamicStore: { NSObject() },
            readPrimaryInterfaceName: { _ in "en7" },
            resolveInterfaceIndex: { _ in ifIndex.withLock { $0 } },
            readInterfaceBytes: { idx in
                guard let rx = counters.withLock({ $0[idx] }) else { return nil }
                return (rx, 0)
            }
        )
        let sampler = SystemSampler(probes: probes)

        _ = await sampler.sample(forceSlowMetrics: true, livePower: false)

        // 模拟 USB 网卡重插：保持同名 en7，但内核分配了新索引 19，旧索引 12 失效
        ifIndex.withLock { $0 = 19 }
        _ = counters.withLock { $0.removeValue(forKey: 12) }
        currentTime.withLock { $0 = $0.addingTimeInterval(1) }
        let afterReconnect = await sampler.sample(forceSlowMetrics: true, livePower: false)
        XCTAssertEqual(afterReconnect.network.downloadBytesPerSecond, 0, accuracy: 0.1)

        currentTime.withLock { $0 = $0.addingTimeInterval(1) }
        counters.withLock { $0[19] = 251_000 }
        let resumed = await sampler.sample(forceSlowMetrics: false, livePower: false)
        XCTAssertEqual(resumed.network.downloadBytesPerSecond, 250_000, accuracy: 1.0)
    }

    /// P1-5 回归：sysctl 单次读取失败绝不用 0 覆盖累计字节基线，避免恢复时出现 GB 级假尖峰
    func testNetworkSingleReadFailurePreservesBaselineWithoutFalseSpike() async {
        let tenGB: UInt64 = 10_000_000_000
        let oneMB: UInt64 = 1_000_000
        let currentTime = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 3_000))
        let step = OSAllocatedUnfairLock(initialState: 0)

        let probes = SystemSampler.Probes(
            now: { currentTime.withLock { $0 } },
            createDynamicStore: { NSObject() },
            readPrimaryInterfaceName: { _ in "en0" },
            resolveInterfaceIndex: { _ in 4 },
            readInterfaceBytes: { _ in
                step.withLock { s in
                    s += 1
                    switch s {
                    case 1: return (tenGB, 0)
                    case 2: return (tenGB + oneMB, 0)
                    case 3: return nil // 单次读取失败
                    default: return (tenGB + 3 * oneMB, 0)
                    }
                }
            }
        )
        let sampler = SystemSampler(probes: probes)

        _ = await sampler.sample(forceSlowMetrics: true, livePower: false)

        currentTime.withLock { $0 = $0.addingTimeInterval(1) }
        let s2 = await sampler.sample(forceSlowMetrics: false, livePower: false)
        XCTAssertEqual(s2.network.downloadBytesPerSecond, Double(oneMB), accuracy: 1.0)

        currentTime.withLock { $0 = $0.addingTimeInterval(1) }
        let s3 = await sampler.sample(forceSlowMetrics: false, livePower: false)
        XCTAssertEqual(s3.network.downloadBytesPerSecond, 0, accuracy: 0.1)

        // 恢复后按 2 秒间隔算 (3 MB - 1 MB) / 2s = 1 MB/s，而不是 10 GB 虚假尖峰
        currentTime.withLock { $0 = $0.addingTimeInterval(1) }
        let s4 = await sampler.sample(forceSlowMetrics: false, livePower: false)
        XCTAssertEqual(s4.network.downloadBytesPerSecond, Double(oneMB), accuracy: 1.0)
    }

    func testLostBatteryHandleClearsStalePowerAndRematches() async {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let fail = OSAllocatedUnfairLock(initialState: false)
        let sampler = SystemSampler(probes: .init(
            matchBatteryService: { attempts.withLock { $0 += 1; return UInt32($0) } },
            readBatteryTelemetry: { service in
                guard !fail.withLock({ $0 }) else { return nil }
                return PowerUsage(voltageVolts: 12, currentAmps: service == 1 ? -2 : 1.5)
            }
        ))
        let discharging = await sampler.sample(forceSlowMetrics: true)
        XCTAssertEqual(discharging.power.batteryWatts, -24)
        fail.withLock { $0 = true }
        let lost = await sampler.sample(forceSlowMetrics: true)
        XCTAssertNil(lost.power.batteryWatts)
        fail.withLock { $0 = false }
        let charged = await sampler.sample(forceSlowMetrics: true)
        XCTAssertEqual(charged.power.batteryWatts, 18)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    func testControlOnlySampleDoesNotAdvanceNetworkOrGPUAndWakeRefreshesStorage() async {
        let time = OSAllocatedUnfairLock(initialState: 0.0)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let sampler = SystemSampler(probes: .init(
            now: { Date(timeIntervalSinceReferenceDate: time.withLock { $0 }) },
            createDynamicStore: { NSObject() }, readPrimaryInterfaceName: { _ in "en0" },
            resolveInterfaceIndex: { _ in 1 },
            readInterfaceBytes: { _ in (time.withLock { $0 } < 5 ? 1000 : 6000, 0) },
            matchGPUServices: { [1] },
            readGPUUtilization: { _ in reads.withLock { $0 += 1 }; return 25 }
        ))
        let first = await sampler.sample()
        XCTAssertTrue(first.didSampleVolume && first.didSampleChip && first.didSampleSSD)
        time.withLock { $0 = 2 }
        let control = await sampler.sample(livePower: true, controlOnly: true)
        XCTAssertTrue(control.didSampleChip)
        XCTAssertFalse(control.didSampleVolume || control.didSampleSSD)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        time.withLock { $0 = 5 }
        let regular = await sampler.sample(recheckVolume: true)
        XCTAssertEqual(regular.network.downloadBytesPerSecond, 1000, accuracy: 0.01)
        XCTAssertTrue(regular.didSampleVolume)
        XCTAssertFalse(regular.didSampleSSD)
        XCTAssertEqual(reads.withLock { $0 }, 2)
        time.withLock { $0 = 6 }
        let wake = await sampler.sample(forceSlowMetrics: true, afterWake: true)
        XCTAssertTrue(wake.didSampleSSD && wake.didSampleChip && wake.didSampleVolume)
    }

    func testSystemSamplerDataIntegrity() async throws {
        let sampler = SystemSampler()
        let demand = SamplingDemand(cpu: true, memory: true, volume: true)
        let first = await sampler.sample(forceSlowMetrics: true, demand: demand)
        let second = await sampler.sample(demand: demand)
        XCTAssertFalse(first.cpu.isAvailable)
        XCTAssertFalse(first.didSampleChip || first.didSampleSSD)
        XCTAssertTrue(first.power.fans.isEmpty)

        XCTAssertEqual(second.cpu.perCore.count, ProcessInfo.processInfo.processorCount)
        XCTAssertEqual(second.memory.totalBytes, ProcessInfo.processInfo.physicalMemory)
        XCTAssertGreaterThan(second.memory.usedBytes, 0)

        let rootVolume = try XCTUnwrap(first.volumes.first { $0.mountPath == "/" })
        let expected = try URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey])
        XCTAssertEqual(rootVolume.totalBytes, Int64(expected.volumeTotalCapacity ?? 0))
    }
}
