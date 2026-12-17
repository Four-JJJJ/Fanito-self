import Synchronization
import XCTest

final class FanProtectionTests: XCTestCase {
    func testHeavyPressureAndMissingPressureAtAcquisitionRejectEvenManualControl() {
        for level in 2...4 {
            let protection = FanProtection(pressure: { level })
            XCTAssertEqual(protection.checkPressure(now: 0, acquiring: true), "heavyPressure")
        }
        let unavailable = FanProtection(pressure: { nil })
        XCTAssertEqual(unavailable.checkPressure(now: 0, acquiring: true), "pressureUnavailable")
    }

    func testModerateRequiresSixtyContinuousSecondsAndLossUsesSeparateDeadline() {
        let pressure = Mutex<Int?>(1)
        let protection = FanProtection(pressure: { pressure.withLock { $0 } })
        XCTAssertNil(protection.checkPressure(now: 0))
        XCTAssertNil(protection.checkPressure(now: 59))
        pressure.withLock { $0 = 0 }
        XCTAssertNil(protection.checkPressure(now: 60))
        pressure.withLock { $0 = 1 }
        XCTAssertNil(protection.checkPressure(now: 70))
        XCTAssertNil(protection.checkPressure(now: 129))
        XCTAssertEqual(protection.checkPressure(now: 130), "sustainedPressure")

        protection.reset()
        pressure.withLock { $0 = nil }
        XCTAssertNil(protection.checkPressure(now: 131))
        XCTAssertNil(protection.checkPressure(now: 140))
        pressure.withLock { $0 = 0 }
        XCTAssertNil(protection.checkPressure(now: 141))
        pressure.withLock { $0 = nil }
        XCTAssertNil(protection.checkPressure(now: 142))
        XCTAssertEqual(protection.checkPressure(now: 152), "pressureUnavailable")
    }

    func testOnlyVerifiedHotspotKeysTripAndMissingValuesAreNotCool() {
        let smc = FakeSMC.appleSilicon(clock: VirtualClock())
        let driver = FanHardwareDriver(store: smc, clock: smc.clock.driverClock)
        setFloat(32, "TC01", in: smc)
        setFloat(100, "TC02", in: smc)
        XCTAssertNil(FanProtection().checkHardware(driver: driver, now: 0, acquiring: true))
        let hot = FanProtection(hotspotKeys: ["TC01", "TC02"], hotspotLimit: 100)
        XCTAssertEqual(hot.checkHardware(driver: driver, now: 0), "hotspot")
        XCTAssertEqual(hot.lastFault?.hotspot, 100)
        hot.reset()
        smc.setKey("TC01", [0, 1], type: "flt ")
        setFloat(.nan, "TC02", in: smc)
        XCTAssertEqual(hot.checkHardware(driver: driver, now: 1, acquiring: true), "hotspotUnavailable")
        hot.reset()
        setFloat(50, "TC01", in: smc)
        setFloat(51, "TC02", in: smc)
        XCTAssertNil(hot.checkHardware(driver: driver, now: 2, acquiring: true))
        smc.removeKey("TC01")
        smc.removeKey("TC02")
        XCTAssertNil(hot.checkHardware(driver: driver, now: 3))
        XCTAssertEqual(hot.checkHardware(driver: driver, now: 13), "hotspotUnavailable")
    }

    func testPartialLossCannotHideHotspotOrDisableProtection() {
        let smc = FakeSMC.appleSilicon(clock: VirtualClock())
        let driver = FanHardwareDriver(store: smc, clock: smc.clock.driverClock)
        let protection = FanProtection(hotspotKeys: ["TC01", "TC02"])
        setFloat(40, "TC01", in: smc)
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 0, acquiring: true), "hotspotUnavailable")
        protection.reset()
        XCTAssertNil(protection.checkHardware(driver: driver, now: 1))
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 11), "hotspotUnavailable")
        protection.reset()
        setFloat(102, "TC01", in: smc)
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 12), "hotspot")
        protection.reset()
        setFloat(42, "TC01", in: smc)
        smc.setKey("TC02", [0, 0, 32, 66], type: "ui32")
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 13, acquiring: true), "hotspotUnavailable")
        protection.reset()
        smc.setKey("TC02", withUnsafeBytes(of: Float(103)) { Array($0) }, type: "flt\0")
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 14), "hotspot")
    }

    func testOnlyConfirmedPositiveTargetsCanStallAndSlowSpinUpRecovers() {
        let protection = FanProtection(startupGrace: 15)
        let smc = FakeSMC.appleSilicon(clock: VirtualClock())
        let driver = FanHardwareDriver(store: smc, clock: smc.clock.driverClock)
        setFloat(0, "F0Ac", in: smc)
        XCTAssertNil(protection.checkHardware(driver: driver, now: 0))
        XCTAssertTrue(protection.fans.isEmpty)
        smc.setKey("F0Md", [1])
        protection.confirmed(targets: [0: 0], now: 1)
        XCTAssertNil(protection.checkHardware(driver: driver, now: 100))
        XCTAssertEqual(protection.fans[0]?.state, .stopped)
        protection.confirmed(targets: [0: 3_000], now: 101)
        setFloat(3_000, "F0Tg", in: smc)
        XCTAssertNil(protection.checkHardware(driver: driver, now: 115))
        XCTAssertEqual(protection.fans[0]?.state, .transition)
        setFloat(2_940, "F0Ac", in: smc)
        XCTAssertNil(protection.checkHardware(driver: driver, now: 116))
        XCTAssertEqual(protection.fans[0]?.state, .tracking)
    }

    func testChangingTargetCannotExcuseStalledSecondFanAndEvidenceSurvivesRelease() throws {
        let protection = FanProtection(startupGrace: 5)
        let smc = FakeSMC.appleSilicon(clock: VirtualClock())
        let driver = FanHardwareDriver(store: smc, clock: smc.clock.driverClock)
        try driver.setTargets([0: 1_500, 1: 4_000])
        protection.confirmed(targets: [0: 1_500, 1: 4_000], now: 0)
        setFloat(1_500, "F0Ac", in: smc)
        setFloat(0, "F1Ac", in: smc)
        XCTAssertNil(protection.checkHardware(driver: driver, now: 5))
        XCTAssertEqual(protection.fans[0]?.state, .tracking)
        XCTAssertEqual(protection.fans[1]?.state, .transition)
        setFloat(4_100, "F1Tg", in: smc)
        protection.confirmed(targets: [0: 1_500, 1: 4_100], now: 12)
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 15), "fan1.stalled")
        try driver.restoreAutomatic()
        protection.reset()
        XCTAssertTrue(protection.fans.isEmpty)
        let fault = try XCTUnwrap(protection.lastFault)
        XCTAssertEqual(fault.fan, 1)
        XCTAssertEqual(fault.commandedAt, 12)
        XCTAssertEqual(fault.observation, FanObservation(mode: 1, target: 4_100, actual: 0))
        XCTAssertTrue(DecisionLog.shared.lines.contains { $0.contains("fault=fan1.stalled") })
        XCTAssertTrue(DecisionLog.shared.lines.contains { $0.contains("actual=0:1500") && $0.contains("1:0.0") })
    }

    func testLostDataIsNotZeroAndDriftIsNotAStall() {
        let smc = FakeSMC.appleSilicon(clock: VirtualClock())
        let driver = FanHardwareDriver(store: smc, clock: smc.clock.driverClock)
        smc.setKey("F0Md", [1])
        setFloat(3_000, "F0Tg", in: smc)
        let protection = FanProtection(startupGrace: 5)
        protection.confirmed(targets: [0: 3_000], now: 0)
        smc.removeKey("F0Ac")
        XCTAssertNil(protection.checkHardware(driver: driver, now: 6))
        XCTAssertEqual(protection.fans[0]?.state, .dataLost)
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 16), "fan0.dataLost")
        XCTAssertNil(protection.lastFault?.observation?.actual)

        protection.reset()
        protection.confirmed(targets: [0: 3_000], now: 17)
        setFloat(900, "F0Ac", in: smc)
        XCTAssertNil(protection.checkHardware(driver: driver, now: 22))
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 32), "fan0.deviation")
        protection.reset()
        protection.confirmed(targets: [0: 3_000], now: 33)
        setFloat(2_000, "F0Tg", in: smc)
        XCTAssertNil(protection.checkHardware(driver: driver, now: 38))
        XCTAssertEqual(protection.fans[0]?.state, .targetRejected)
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 48), "fan0.targetRejected")
        protection.reset()
        protection.confirmed(targets: [0: 3_000], now: 49)
        smc.setKey("F0Md", [3])
        XCTAssertNil(protection.checkHardware(driver: driver, now: 54))
        XCTAssertEqual(protection.fans[0]?.state, .unlocked)
        XCTAssertEqual(protection.checkHardware(driver: driver, now: 64), "fan0.unlocked")
    }

    private func setFloat(_ value: Float, _ name: String, in smc: FakeSMC) {
        smc.setKey(name, withUnsafeBytes(of: value) { Array($0) }, type: "flt ")
    }
}
