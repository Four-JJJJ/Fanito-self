import IOKit
import IOKit.ps
import XCTest
@testable import Fanito

final class SensorFallbackTests: XCTestCase {
    /// 只在内存里假装 SMC：一个键，类型和字节可调，不碰真实硬件。
    private final class FakeSMC {
        var now = 0.0
        var missing = false
        /// 读字节也报 0x84：模拟读到过的键一时消失（睡眠唤醒等）
        var bytesMissing = false
        var type = "flt "
        var bytes: [UInt8] = [0, 0, 0, 0]
        var keyInfoReads = 0

        func reader() -> SMCSensorReader {
            SMCSensorReader(probes: .init(
                uptime: { self.now },
                open: { 1 },
                close: { _ in },
                call: { _, input, output in
                    if input.data8 == 9 {
                        self.keyInfoReads += 1
                        output.result = self.missing ? 0x84 : 0
                        output.keyInfo.dataType = SMCSensorReader.fourCharacterCode(self.type)!
                        output.keyInfo.dataSize = UInt32(self.bytes.count)
                    } else {
                        output.result = self.bytesMissing ? 0x84 : 0
                        withUnsafeMutableBytes(of: &output.bytes) { $0.copyBytes(from: self.bytes) }
                    }
                    return kIOReturnSuccess
                }
            ))
        }
    }

    private func read(_ type: String, _ bytes: [UInt8]) -> Double? {
        let smc = FakeSMC()
        smc.type = type
        smc.bytes = bytes
        return smc.reader().value(for: "PSTR")
    }

    // MARK: - 电源列表

    func testPicksOnlyTheInternalBatteryFromPowerSources() {
        let ups: [String: Any] = [kIOPSTypeKey: "UPS", kIOPSCurrentCapacityKey: 90.0]
        let battery: [String: Any] = [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSCurrentCapacityKey: 55.0]
        XCTAssertEqual(SystemSampler.internalBattery(in: [ups, battery])?[kIOPSCurrentCapacityKey] as? Double, 55)
        XCTAssertNil(SystemSampler.internalBattery(in: [ups]))
        XCTAssertNil(SystemSampler.internalBattery(in: []))
    }

    func testBatteryHealthUsesReportedMaximumCapacityOnly() {
        func report(_ capacity: String) -> Data {
            Data("""
            {"SPPowerDataType":[{"_name":"sppower_information"},
            {"_name":"spbattery_information","sppower_battery_health_info":{
              "sppower_battery_cycle_count":42,"sppower_battery_health":"Good",
              "sppower_battery_health_maximum_capacity":"\(capacity)"}}]}
            """.utf8)
        }
        XCTAssertEqual(SystemSampler.batteryHealthPercent(in: report("87%")), 87)
        XCTAssertEqual(SystemSampler.batteryHealthPercent(in: report("100%")), 100)
        for invalid in ["", "0%", "101%", "NaN%", "80"] {
            XCTAssertNil(SystemSampler.batteryHealthPercent(in: report(invalid)))
        }
        XCTAssertNil(SystemSampler.batteryHealthPercent(in: Data(#"{"SPPowerDataType":[]}"#.utf8)))
        XCTAssertNil(SystemSampler.batteryHealthPercent(in: Data()))
    }

    @MainActor
    func testPowerTooltipSeparatesChargeHealthAndCycles() {
        let graphic = PowerFlowGraphic(frame: .zero)
        var power = PowerUsage(batteryPercent: 80, isExternalPowerConnected: true, cycleCount: 42, batteryHealthPercent: 87)
        let rows = graphic.powerTooltip(power, emphasized: 1).rows
        XCTAssertEqual(rows.suffix(3).map(\.value), ["80%", "87%", "42"])
        XCTAssertEqual(rows.dropLast().last?.name, FanitoLocalization.string("Battery health"))
        power.batteryHealthPercent = nil
        XCTAssertEqual(graphic.powerTooltip(power, emphasized: 1).rows.suffix(2).map(\.value), ["80%", "42"])
        power.batteryPercent = nil
        power.batteryHealthPercent = 87
        XCTAssertEqual(graphic.powerTooltip(power, emphasized: 1).rows.count, 1)
    }

    // MARK: - SSD

    func testNVMeTemperatureAcceptsOnlyTenToOneTwentyCelsius() {
        var celsius = 0.0
        XCTAssertFalse(FanitoNVMeValidCelsius(0, &celsius))
        XCTAssertFalse(FanitoNVMeValidCelsius(273, &celsius))
        XCTAssertFalse(FanitoNVMeValidCelsius(283, &celsius)) // 9.85 °C
        XCTAssertTrue(FanitoNVMeValidCelsius(284, &celsius))
        XCTAssertEqual(celsius, 10.85, accuracy: 0.001)
        XCTAssertTrue(FanitoNVMeValidCelsius(393, &celsius)) // 119.85 °C
        XCTAssertFalse(FanitoNVMeValidCelsius(394, &celsius))
    }

    // MARK: - CPU 取值顺序

    private func reading(_ source: String, _ value: Double) -> TemperatureReading? {
        TemperatureReading.single(source: source, name: source, value: value)
    }

    func testCPUResolutionOrderAndLaziness() {
        var calls: [String] = []
        func resolve(hid: Double?, table: Double?, intel: Double?, tdie: Double?) -> TemperatureReading? {
            calls = []
            return AppleChipSensors.resolveCPU(
                hid: hid.flatMap { reading("HID MTR", $0) },
                keyTable: { calls.append("table"); return table.flatMap { self.reading("table", $0) } },
                intel: { calls.append("intel"); return intel.flatMap { self.reading("intel", $0) } },
                tdie: { calls.append("tdie"); return tdie.flatMap { self.reading("PMU tdie", $0) } }
            )
        }
        var result = resolve(hid: 50, table: 60, intel: 70, tdie: 80)
        XCTAssertEqual(result?.value, 50)
        XCTAssertEqual(result?.source, "HID MTR")
        XCTAssertTrue(calls.isEmpty)
        result = resolve(hid: nil, table: 60, intel: 70, tdie: 80)
        XCTAssertEqual(result?.value, 60)
        XCTAssertEqual(result?.source, "table")
        XCTAssertEqual(calls, ["table"], "键表读到了就不能求值 tdie")
        result = resolve(hid: nil, table: nil, intel: 70, tdie: 80)
        XCTAssertEqual(result?.source, "intel")
        XCTAssertEqual(calls, ["table", "intel"], "Intel 读到了也不能求值 tdie")
        result = resolve(hid: nil, table: nil, intel: nil, tdie: 80)
        XCTAssertEqual(result?.value, 80)
        XCTAssertEqual(result?.source, "PMU tdie")
        XCTAssertEqual(calls, ["table", "intel", "tdie"])
        XCTAssertNil(resolve(hid: nil, table: nil, intel: nil, tdie: nil))
    }

    func testGPUResolutionOrderAndLaziness() {
        var calls: [String] = []
        func resolve(hid: Double?, table: Double?, intel: Double?) -> TemperatureReading? {
            calls = []
            return AppleChipSensors.resolveGPU(
                hid: hid.flatMap { reading("HID MTR", $0) },
                keyTable: { calls.append("table"); return table.flatMap { self.reading("table", $0) } },
                intel: { calls.append("intel"); return intel.flatMap { self.reading("intel", $0) } }
            )
        }
        XCTAssertEqual(resolve(hid: 40, table: 50, intel: 60)?.source, "HID MTR")
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(resolve(hid: nil, table: 50, intel: 60)?.source, "table")
        XCTAssertEqual(resolve(hid: nil, table: nil, intel: 60)?.source, "intel")
        XCTAssertNil(resolve(hid: nil, table: nil, intel: nil))
    }

    func testReadingAveragesSensorsAndRejectsEmpty() {
        let sensors = [TemperatureSensor(name: "CPU Tp01", valueCelsius: 40), TemperatureSensor(name: "CPU Tp05", valueCelsius: 60)]
        let result = TemperatureReading(source: "SMC M1 table", sensors: sensors)
        XCTAssertEqual(result?.value, 50)
        XCTAssertEqual(result?.sensors.map(\.name), ["CPU Tp01", "CPU Tp05"])
        XCTAssertNil(TemperatureReading(source: "SMC M1 table", sensors: []))
    }

    func testSMCTableSourceNamesGeneration() {
        XCTAssertEqual(AppleChipSensors.smcTableSource(brand: "Apple M5 Pro"), "SMC M5 table")
        XCTAssertEqual(AppleChipSensors.smcTableSource(brand: "Apple A18 Pro"), "SMC A18 Pro table")
        XCTAssertEqual(AppleChipSensors.smcTableSource(brand: "Apple Silicon"), "SMC table")
    }

    // MARK: - NVMe 选盘

    private func selectNVMe(internalCount: Int, externalCount: Int, readable: Set<String>) -> (ok: Bool, tried: [String], picked: String?) {
        var tried: [String] = []
        var isInternal = ObjCBool(false)
        var index = 0
        let ok = FanitoNVMeSelectSource(UInt(internalCount), UInt(externalCount), { isInt, i in
            let name = "\(isInt ? "int" : "ext")\(i)"
            tried.append(name)
            return readable.contains(name)
        }, &isInternal, &index)
        return (ok, tried, ok ? "\(isInternal.boolValue ? "int" : "ext")\(index)" : nil)
    }

    func testNVMeInternalReadFailureNeverFallsBackToExternal() {
        let result = selectNVMe(internalCount: 1, externalCount: 1, readable: ["ext0"])
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.tried, ["int0"])
    }

    func testNVMeUsesNextInternalBeforeFailing() {
        let result = selectNVMe(internalCount: 2, externalCount: 1, readable: ["int1", "ext0"])
        XCTAssertEqual(result.picked, "int1")
        XCTAssertEqual(result.tried, ["int0", "int1"])
    }

    func testNVMeFallsBackToExternalOnlyWithoutInternalDrive() {
        let result = selectNVMe(internalCount: 0, externalCount: 2, readable: ["ext1"])
        XCTAssertEqual(result.picked, "ext1")
        XCTAssertFalse(selectNVMe(internalCount: 0, externalCount: 0, readable: []).ok)
    }

    // MARK: - HID 探测间隔

    func testHIDProbeStopsOnlyWhenMTRAndGPUBothFound() {
        XCTAssertEqual(FanitoHIDProbeDelay(true, false, true), .infinity)
        XCTAssertEqual(FanitoHIDProbeDelay(true, true, true), .infinity)
        // tdie 加 GPU 但没有 MTR：不能停，300 秒后再查
        XCTAssertEqual(FanitoHIDProbeDelay(false, true, true), 300)
        XCTAssertEqual(FanitoHIDProbeDelay(false, true, false), 300)
        XCTAssertEqual(FanitoHIDProbeDelay(true, false, false), 300)
        XCTAssertEqual(FanitoHIDProbeDelay(false, false, true), 60)
        XCTAssertEqual(FanitoHIDProbeDelay(false, false, false), 60)
    }

    func testTemperatureRangeIncludesHotReadings() {
        XCTAssertTrue(SensorLimits.temperature.contains(110))
        XCTAssertTrue(SensorLimits.temperature.contains(120))
        XCTAssertFalse(SensorLimits.temperature.contains(120.5))
        XCTAssertFalse(SensorLimits.temperature.contains(9.9))
    }

    // MARK: - 风扇转速

    func testFanSpeedMustBeFiniteAndBelowOneHundredThousand() {
        XCTAssertTrue(SensorLimits.isPlausibleFanSpeed(0))
        XCTAssertTrue(SensorLimits.isPlausibleFanSpeed(6_500))
        XCTAssertTrue(SensorLimits.isPlausibleFanSpeed(99_999))
        XCTAssertFalse(SensorLimits.isPlausibleFanSpeed(100_000))
        XCTAssertFalse(SensorLimits.isPlausibleFanSpeed(-1))
        XCTAssertFalse(SensorLimits.isPlausibleFanSpeed(.nan))
        XCTAssertFalse(SensorLimits.isPlausibleFanSpeed(.infinity))
    }

    // MARK: - SMC 键不存在只暂缓一分钟

    func testMissingKeyIsRetriedAfterSixtySeconds() {
        let smc = FakeSMC()
        smc.bytes = [1]
        smc.type = "ui8 "
        let reader = smc.reader()
        smc.missing = true
        XCTAssertNil(reader.value(for: "Tp01"))
        smc.missing = false
        smc.now = 59
        XCTAssertNil(reader.value(for: "Tp01"), "60 秒内不重试")
        XCTAssertEqual(smc.keyInfoReads, 1)
        smc.now = 60
        XCTAssertEqual(reader.value(for: "Tp01"), 1)
        XCTAssertEqual(smc.keyInfoReads, 2)
    }

    func testKeyReadBeforeIsNotBlacklistedByOneTransientNotFound() {
        let smc = FakeSMC()
        smc.bytes = [7]
        smc.type = "ui8 "
        let reader = smc.reader()
        XCTAssertEqual(reader.value(for: "Tp01"), 7)
        smc.missing = true
        smc.bytesMissing = true
        XCTAssertNil(reader.value(for: "Tp01"), "这一次照实返回读不到")
        smc.missing = false
        smc.bytesMissing = false
        XCTAssertEqual(reader.value(for: "Tp01"), 7, "读到过的键不进 60 秒黑名单，下次照常读")
    }

    func testMissingKeyStaysMissingWhenStillAbsentAfterRetry() {
        let smc = FakeSMC()
        smc.missing = true
        let reader = smc.reader()
        XCTAssertNil(reader.value(for: "Tp01"))
        smc.now = 61
        XCTAssertNil(reader.value(for: "Tp01"))
        smc.now = 100
        XCTAssertNil(reader.value(for: "Tp01"))
        XCTAssertEqual(smc.keyInfoReads, 2, "重试失败后重新计 60 秒")
    }

    // MARK: - PSTR 与定点解码

    func testDecodesGenericFixedPointTypes() {
        XCTAssertEqual(read("fp88", [0x01, 0x80]), 1.5)
        XCTAssertEqual(read("fpc4", [0x01, 0x80]), 24)
        XCTAssertEqual(read("sp78", [0x0a, 0x80]), 10.5)
        XCTAssertEqual(read("sp2d", [0x00, 0x20]), 0x20 / 8192.0) // 2 + 13 = 15 位
        XCTAssertNil(read("sp88", [0x01, 0x80]), "有符号类型位数应为 15")
        XCTAssertNil(read("fp78", [0x01, 0x80]), "无符号类型位数应为 16")
        XCTAssertNil(read("fpzz", [0x01, 0x80]))
        XCTAssertNil(read("fp88", [0x01]))
    }

    func testDecodesIoftAsFortyEightPointSixteen() {
        // 12.5 W = 0xC8000，按本机字节序（小端）存放
        XCTAssertEqual(read("ioft", [0x00, 0x80, 0x0c, 0, 0, 0, 0, 0]), 12.5)
        XCTAssertNil(read("ioft", [0, 0, 0, 0]))
    }

    func testKeepsExistingTypeBehavior() {
        XCTAssertEqual(read("fpe2", [0x21, 0x98]), 2150)
        XCTAssertEqual(read("sp78", [0xfe, 0x80]), -1.5)
        XCTAssertEqual(read("flt ", [0x00, 0x60, 0x06, 0x45]), 2150)
    }

    func testSystemWattsOnlyAcceptsHalfWattToFiveHundred() {
        XCTAssertNil(SensorLimits.plausibleSystemWatts(nil))
        XCTAssertNil(SensorLimits.plausibleSystemWatts(0.4))
        XCTAssertNil(SensorLimits.plausibleSystemWatts(.nan))
        XCTAssertNil(SensorLimits.plausibleSystemWatts(500.1))
        XCTAssertEqual(SensorLimits.plausibleSystemWatts(0.5), 0.5)
        XCTAssertEqual(SensorLimits.plausibleSystemWatts(30.4), 30.4)
        XCTAssertEqual(SensorLimits.plausibleSystemWatts(500), 500)
    }

    // MARK: - GPU

    func testGPUUtilizationSkipsPoweredOffAcceleratorsAndMissingKeys() {
        let stats: [String: Any] = ["Device Utilization %": 37]
        XCTAssertEqual(SystemSampler.gpuUtilization(statistics: stats, agcInfo: nil), 37)
        XCTAssertEqual(SystemSampler.gpuUtilization(statistics: stats, agcInfo: ["poweredOffByAGC": 0]), 37)
        XCTAssertNil(SystemSampler.gpuUtilization(statistics: stats, agcInfo: ["poweredOffByAGC": 1]))
        XCTAssertEqual(SystemSampler.gpuUtilization(statistics: ["GPU Activity(%)": 12], agcInfo: nil), 12)
        XCTAssertEqual(
            SystemSampler.gpuUtilization(
                statistics: ["Device Utilization %": 5, "GPU Activity(%)": 90], agcInfo: nil
            ),
            5
        )
        XCTAssertNil(SystemSampler.gpuUtilization(statistics: ["Other": 1], agcInfo: nil))
        XCTAssertNil(SystemSampler.gpuUtilization(statistics: nil, agcInfo: nil))
    }
}
