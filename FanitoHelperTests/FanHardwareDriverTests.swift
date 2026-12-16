import XCTest

final class FanHardwareDriverTests: XCTestCase {
    private var clock: VirtualClock!
    /// 驱动析构时会兜底交还，所以要活到用例结束，不能用完即弃。
    private var drivers: [FanHardwareDriver] = []

    override func setUp() {
        clock = VirtualClock()
        drivers = []
    }

    private func makeDriver(_ smc: FakeSMC, abort: UnlockAbort = UnlockAbort()) -> FanHardwareDriver {
        let driver = FanHardwareDriver(store: smc, unlockTiming: .hardware, clock: clock.driverClock, abort: abort)
        drivers.append(driver)
        return driver
    }

    private func silicon(forceTest: Bool = true, modeFormat: String = "F%dMd") -> FakeSMC {
        FakeSMC.appleSilicon(clock: clock, forceTest: forceTest, modeFormat: modeFormat)
    }

    /// 让虚拟时间走一段，结算还没生效的异步写入。
    private func advance(_ seconds: TimeInterval) {
        clock.driverClock.sleep(seconds)
    }

    private let targets: [Int: Float] = [0: 3000, 1: 3200]

    // MARK: Ftst 解锁

    func testManualWriteWithoutForceTestIsReclaimedSoDriverUnlocksFirst() throws {
        let smc = silicon()
        smc.unlockTransition = 8
        let driver = makeDriver(smc)
        try driver.setTargets(targets)

        let log = smc.writeLog
        let ftst = try XCTUnwrap(log.firstIndex { $0.key == "Ftst" && $0.bytes == [1] })
        let firstMode = try XCTUnwrap(log.firstIndex { $0.key == "F0Md" && $0.bytes == [1] })
        XCTAssertLessThan(ftst, firstMode, "要先置位 Ftst 再写手动")
        XCTAssertGreaterThan(clock.slept, 7.9, "解锁过渡期内的写入不算数，要一直等到读回手动")
        advance(10)
        XCTAssertEqual(smc.bytes("F0Md"), [1])
        XCTAssertEqual(smc.bytes("F1Md"), [1])
    }

    func testUnlockSkipsRewritingForceTestWhenAlreadySet() throws {
        let smc = silicon()
        smc.setKey("Ftst", [1])
        try makeDriver(smc).setTargets(targets)
        XCTAssertTrue(smc.writes(to: "Ftst").isEmpty, "Ftst 已是 1 时重复写可能重启解锁过渡")
        XCTAssertEqual(smc.bytes("F0Md"), [1])
    }

    func testUnlockTimeoutRollsBackWholeMachine() throws {
        let smc = silicon()
        smc.ignoresManualWrites = true
        let driver = makeDriver(smc)

        XCTAssertThrowsError(try driver.setTargets(targets)) { error in
            guard case FanHardwareError.unlockTimeout(let fan) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(fan, 0)
        }
        advance(5)
        XCTAssertEqual(smc.bytes("Ftst"), [0], "回滚要清掉 Ftst")
        XCTAssertNotEqual(smc.bytes("F0Md"), [1])
        XCTAssertNotEqual(smc.bytes("F1Md"), [1])
        XCTAssertGreaterThanOrEqual(clock.slept, FanControlTiming.manualModeUnlockDeadline)
        XCTAssertFalse(driver.needsAutomaticRestore, "回滚读回确认后不再需要兜底交还")
    }

    func testUnlockIsInterruptedWhenAbortIsSet() {
        let smc = silicon()
        smc.unlockTransition = 20
        let abort = UnlockAbort()
        abort.beginHandBack()
        XCTAssertThrowsError(try makeDriver(smc, abort: abort).setTargets(targets)) { error in
            guard case FanHardwareError.interrupted = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: 交还

    func testModeThreeCountsAsHandedBack() throws {
        let smc = silicon()
        smc.setKey("F0Md", [3])
        smc.setKey("F1Md", [3])
        let driver = makeDriver(smc)
        try driver.restoreAutomatic()
        XCTAssertFalse(driver.needsAutomaticRestore)
        XCTAssertEqual(smc.bytes("F0Md"), [0], "仍会按流程写 0，但读到 3 就不必再等")
    }

    func testHandBackClearsForceTestPollsReadbackAndZeroesTargets() throws {
        let smc = silicon()
        let driver = makeDriver(smc)
        try driver.setTargets(targets)
        advance(1)
        // 写 0 和清 Ftst 都是异步生效，约 2 秒后 macOS 接管成模式 3
        smc.writeDelay = ["F0Md": 0.5, "F1Md": 0.5, "Ftst": 0.8]
        smc.handsBackToSystemAfter = 1.5
        let before = clock.slept

        try driver.restoreAutomatic()

        XCTAssertGreaterThan(clock.slept, before, "写完立刻读回仍是手动，必须轮询而不是判失败")
        XCTAssertEqual(smc.bytes("Ftst"), [0])
        XCTAssertEqual(smc.float("F0Tg"), 0)
        XCTAssertEqual(smc.float("F1Tg"), 0)
        advance(3)
        XCTAssertEqual(smc.bytes("F0Md"), [3])
        XCTAssertFalse(driver.needsAutomaticRestore)
    }

    func testHandBackReportsStuckForceTest() throws {
        let smc = silicon()
        smc.setKey("Ftst", [1])
        smc.writeDelay["Ftst"] = 1_000
        let driver = makeDriver(smc)
        XCTAssertThrowsError(try driver.restoreAutomatic()) { error in
            guard case FanHardwareError.forceTestStuck = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(driver.needsAutomaticRestore, "没确认交还就保留兜底")
    }

    func testHandBackKeepsTargetOfFanThatStaysManual() throws {
        let smc = silicon()
        let driver = makeDriver(smc)
        try driver.setTargets(targets)
        smc.writeFailures["F0Md"] = FakeSMC.rejected

        XCTAssertThrowsError(try driver.restoreAutomatic()) { error in
            guard case FanHardwareError.operation(let key, FakeSMC.rejected) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(key, "F0Md")
        }
        XCTAssertEqual(smc.float("F0Tg"), 3000, "还在手动的风扇绝不清目标")
        XCTAssertEqual(smc.float("F1Tg"), 0)
        XCTAssertTrue(driver.needsAutomaticRestore)
    }

    // MARK: 老 Intel：FS! 位掩码与 fpe2

    func testForceMaskBitsAreSetAndCleared() throws {
        let smc = FakeSMC.legacyIntel(clock: clock)
        smc.setKey("FS! ", [0x01, 0x00], type: "ui16") // 高位的无关位要保留
        let driver = makeDriver(smc)
        try driver.setTargets(targets)
        XCTAssertEqual(smc.bytes("FS! "), [0x01, 0x03])

        try driver.restoreAutomatic()
        XCTAssertEqual(smc.bytes("FS! "), [0x00, 0x00])
        XCTAssertFalse(driver.needsAutomaticRestore)
    }

    func testHandBackFailsWhenMaskBitStaysSet() throws {
        let smc = FakeSMC.legacyIntel(clock: clock)
        let driver = makeDriver(smc)
        try driver.setTargets(targets)
        smc.writeFailures["FS! "] = FakeSMC.rejected
        XCTAssertThrowsError(try driver.restoreAutomatic())
        XCTAssertEqual(smc.bytes("FS! "), [0x00, 0x03])
    }

    func testFpe2TargetIsEncodedAndClampedToFanLimits() throws {
        let smc = FakeSMC.legacyIntel(clock: clock)
        try makeDriver(smc).setTargets([0: 3000, 1: 9000])
        XCTAssertEqual(smc.bytes("F0Tg"), [0x2E, 0xE0], "3000 rpm * 4 = 12000 = 0x2EE0")
        XCTAssertEqual(smc.float("F1Tg"), 6500, "超过最大值要夹到 Mx")
    }

    func testFloatTargetIsEncodedNativeEndianAndClamped() throws {
        let smc = silicon(forceTest: false)
        try makeDriver(smc).setTargets([0: 3000.5, 1: 100])
        XCTAssertEqual(smc.bytes("F0Tg"), withUnsafeBytes(of: Float(3000.5)) { Array($0) })
        XCTAssertEqual(smc.float("F1Tg"), 1300, "低于最小值要抬到 Mn")
    }

    // MARK: 模式键探测

    func testLowercaseModeKeyIsDetectedAndNoForceTestWritesDirectly() throws {
        let smc = silicon(forceTest: false, modeFormat: "F%dmd")
        try makeDriver(smc).setTargets(targets)
        XCTAssertEqual(smc.bytes("F0md"), [1])
        XCTAssertEqual(clock.slept, 0, "没有 Ftst 的机器不用等解锁")
    }

    func testMissingModeKeyIsDistinctFromFailedRead() throws {
        // SMC 明确说所有模式键都不存在 -> modeKeyMissing
        let missing = silicon()
        missing.removeKey("F0Md")
        missing.removeKey("F1Md")
        XCTAssertThrowsError(try makeDriver(missing).setTargets(targets)) { error in
            guard case FanHardwareError.modeKeyMissing = error else { return XCTFail("\(error)") }
        }

        // 读取没答上（超时）不能当成「没有键」，抛原始错误，恢复后下一次请求能成功
        let slow = silicon()
        slow.readFailures["F0Md"] = FakeSMC.timeout
        let driver = makeDriver(slow)
        XCTAssertThrowsError(try driver.setTargets(targets)) { error in
            guard case FanHardwareError.operation("F0Md", FakeSMC.timeout) = error else { return XCTFail("\(error)") }
        }
        slow.readFailures = [:]
        try driver.setTargets(targets)
        advance(1)
        XCTAssertEqual(slow.bytes("F0Md"), [1])
    }

    // MARK: 多风扇

    func testRequestMustCoverEveryFan() {
        let smc = silicon()
        XCTAssertThrowsError(try makeDriver(smc).setTargets([0: 3000])) { error in
            guard case FanHardwareError.incompleteFanSet(let expected, let received) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(expected, 2)
            XCTAssertEqual(received, 1)
        }
        XCTAssertTrue(smc.writeLog.isEmpty, "不完整的请求不能写任何东西")
    }

    func testSecondFanFailureRollsBackFirstFan() throws {
        let smc = silicon()
        smc.writeFailures["F1Tg"] = FakeSMC.rejected
        let driver = makeDriver(smc)
        XCTAssertThrowsError(try driver.setTargets(targets)) { error in
            guard case FanHardwareError.operation("F1Tg", FakeSMC.rejected) = error else { return XCTFail("\(error)") }
        }
        smc.writeFailures = [:]
        advance(5)
        XCTAssertNotEqual(smc.bytes("F0Md"), [1], "第一只风扇也要回滚")
        XCTAssertEqual(smc.bytes("Ftst"), [0])
        XCTAssertEqual(smc.float("F0Tg"), 0)
    }

    // MARK: Ftst 写入被 SMC 拒绝时的退路

    func testFallbackSucceedsWhenForceTestIsRejectedButManualModeHolds() throws {
        let smc = silicon()
        smc.writeFailures["Ftst"] = FakeSMC.rejected
        smc.reclaimsManualAfter = nil
        let driver = makeDriver(smc)

        try driver.setTargets(targets)

        advance(10)
        XCTAssertEqual(smc.bytes("F0Md"), [1])
        XCTAssertEqual(smc.bytes("F1Md"), [1])
        XCTAssertEqual(smc.float("F0Tg"), 3000)
        XCTAssertGreaterThanOrEqual(clock.slept, 3, "要等一个稳定期再确认")
    }

    func testFallbackWaitsForDelayedManualModeBeforeJudging() throws {
        let smc = silicon()
        smc.writeFailures["Ftst"] = FakeSMC.rejected
        smc.reclaimsManualAfter = nil
        smc.writeDelay["F0Md"] = 0.5
        let driver = makeDriver(smc)

        try driver.setTargets(targets)

        advance(10)
        XCTAssertEqual(smc.bytes("F0Md"), [1])
        XCTAssertEqual(smc.bytes("F1Md"), [1])
        XCTAssertEqual(smc.float("F0Tg"), 3000)
    }

    func testFallbackFailsAndRollsBackWhenManualModeIsReclaimed() throws {
        let smc = silicon()
        smc.writeFailures["Ftst"] = FakeSMC.rejected
        smc.reclaimsManualAfter = 2
        let driver = makeDriver(smc)

        XCTAssertThrowsError(try driver.setTargets(targets)) { error in
            guard case FanHardwareError.operation("Ftst", FakeSMC.rejected) = error else { return XCTFail("\(error)") }
        }
        advance(5)
        XCTAssertNotEqual(smc.bytes("F0Md"), [1])
        XCTAssertNotEqual(smc.bytes("F1Md"), [1])
        XCTAssertEqual(smc.float("F0Tg"), 0, "整机回滚后不留目标")
    }

    func testNoFallbackWhenForceTestFailsWithoutSMCRejection() {
        let smc = silicon()
        smc.writeFailures["Ftst"] = FakeSMC.timeout
        smc.reclaimsManualAfter = nil
        XCTAssertThrowsError(try makeDriver(smc).setTargets(targets)) { error in
            guard case FanHardwareError.operation("Ftst", FakeSMC.timeout) = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(smc.writeLog.contains { $0.key == "F0Md" && $0.bytes == [1] }, "超时不是明确拒绝，不能退到直写模式键")
    }

    func testRememberedForceTestRejectionSkipsRewriteAndSettleWhileModeHolds() throws {
        let smc = silicon()
        smc.writeFailures["Ftst"] = FakeSMC.rejected
        smc.reclaimsManualAfter = nil
        let driver = makeDriver(smc)

        try driver.setTargets(targets)
        let sleptAfterFirst = clock.slept
        let ftstAttempts = smc.writeAttempts.filter { $0 == "Ftst" }.count

        try driver.setTargets([0: 3500, 1: 3600])

        XCTAssertLessThan(clock.slept - sleptAfterFirst, 1, "模式键读回已是手动，不能再等稳定期")
        XCTAssertEqual(smc.writeAttempts.filter { $0 == "Ftst" }.count, ftstAttempts, "不再重写被拒的 Ftst")
        XCTAssertEqual(smc.float("F0Tg"), 3500)
    }

    func testRememberedRejectionRedoesDirectWriteWhenModeWasTakenBack() throws {
        let smc = silicon()
        smc.writeFailures["Ftst"] = FakeSMC.rejected
        smc.reclaimsManualAfter = nil
        let driver = makeDriver(smc)
        try driver.setTargets(targets)

        smc.setKey("F0Md", [3])
        smc.setKey("F1Md", [3])
        let before = clock.slept
        try driver.setTargets(targets)

        XCTAssertGreaterThanOrEqual(clock.slept - before, 3, "被收回后要重新直写并等稳定期")
        XCTAssertEqual(smc.bytes("F0Md"), [1])
    }

    func testDirectModeWriteErrorIsReportedInsteadOfForceTestError() {
        let smc = silicon()
        smc.writeFailures["Ftst"] = FakeSMC.rejected
        smc.writeFailures["F0Md"] = FakeSMC.rejected
        XCTAssertThrowsError(try makeDriver(smc).setTargets(targets)) { error in
            guard case FanHardwareError.operation("F0Md", FakeSMC.rejected) = error else { return XCTFail("\(error)") }
        }
    }

    func testReplyTimeoutBudgetIncludesDirectManualModeHold() {
        let perFan = FanControlTiming.manualModeUnlockSettle + FanControlTiming.manualModeUnlockDeadline
            + FanControlTiming.directManualModeHold + FanControlTiming.perFanIOAllowance
        XCTAssertEqual(FanControlTiming.writeReplyTimeout(fanCount: 2, base: 0),
                       2 * perFan + FanControlTiming.handBackWorstCase)
        XCTAssertEqual(FanHardwareDriver.UnlockTiming.hardware.manualHold, FanControlTiming.directManualModeHold)
    }
}
