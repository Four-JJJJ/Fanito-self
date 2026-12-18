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
            guard case FanHardwareError.operation(let key, FakeSMC.rejected, _, _) = error else { return XCTFail("\(error)") }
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
        XCTAssertEqual(smc.bytes("FS! "), [0x01, 0x00])
        XCTAssertFalse(driver.needsAutomaticRestore)
    }

    func testMaskUsesActualWidthAndRetriesIgnoredWrites() throws {
        for (format, initial) in [("ui8 ", [UInt8(128)]), ("ui16", [128, 0]), ("ui32", [128, 0, 0, 0])] {
            let smc = FakeSMC.legacyIntel(clock: clock)
            smc.setKey("FS! ", initial, type: format)
            let driver = makeDriver(smc)
            smc.ignoreNextWrites["FS! "] = 1
            try driver.setTargets(targets)
            var expected = initial
            expected[expected.count - 1] |= 3
            XCTAssertEqual(smc.bytes("FS! "), expected)
            XCTAssertEqual(smc.writes(to: "FS! "), [expected, expected])
            smc.ignoreNextWrites["FS! "] = 1
            try driver.restoreAutomatic()
            XCTAssertEqual(smc.writes(to: "FS! ").suffix(2), [initial, initial])
            XCTAssertEqual(smc.bytes("FS! "), initial)
        }
    }

    func testFpe2RoundsToNearestQuarterRPM() throws {
        let smc = FakeSMC.legacyIntel(clock: clock)
        try makeDriver(smc).setTargets([0: 3000.24, 1: 3200.51])
        XCTAssertEqual(smc.float("F0Tg"), 3000.25)
        XCTAssertEqual(smc.float("F1Tg"), 3200.5)
    }

    func testPreflightRejectsWholeBatchBeforeAnyWrite() {
        func bytes(_ value: Float) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }
        let invalid: [(String, [UInt8], String)] = [
            ("F1Mn", bytes(7000), "flt "), ("F1Mn", bytes(6500), "flt "), ("F1Mn", bytes(-1), "flt "),
            ("F1Mx", bytes(.infinity), "flt "), ("F1Mn", bytes(.nan), "flt "), ("F1Tg", bytes(.nan), "flt "),
            ("F1Mx", bytes(6500), "ui32"), ("F1Tg", [0, 0], "flt "), ("F1Tg", bytes(0), "fpe2"),
            ("F1Mn", [0, 1], "ui16"), ("FNum", [2, 1], "ui8 "), ("F1Md", [0, 0], "ui16"),
            ("Ftst", [0, 0], "ui16"), ("F1Tg", [0, 0], "ui16")
        ]
        for (key, raw, type) in invalid {
            let smc = silicon()
            smc.setKey(key, raw, type: type)
            XCTAssertThrowsError(try makeDriver(smc).setTargets(targets), key)
            XCTAssertTrue(smc.writeAttempts.isEmpty, "\(key) \(type) \(smc.writeAttempts)")
        }
    }

    func testTopologyCapturedOnceAndDelayedTargetConfirmed() throws {
        let smc = silicon()
        smc.writeDelay["F1Tg"] = 0.6
        try makeDriver(smc).setTargets(targets)
        XCTAssertEqual(smc.readAttempts.filter { $0 == "FNum" }.count, 1)
        XCTAssertEqual(smc.float("F1Tg"), 3200)
    }

    func testIgnoredTargetOrModeRollsBackAllFans() {
        for key in ["F1Tg", "F1Md"] {
            let smc = silicon(forceTest: false)
            smc.ignoreNextWrites[key] = 1
            let driver = makeDriver(smc)
            XCTAssertThrowsError(try driver.setTargets(targets), key)
            XCTAssertEqual(smc.bytes("F0Md"), [0])
            XCTAssertEqual(smc.bytes("F1Md"), [0])
            XCTAssertFalse(driver.needsAutomaticRestore)
        }
    }

    func testUnknownForceTestIsNeverSuccessfulHandBack() throws {
        let smc = silicon()
        smc.readFailures["Ftst"] = FakeSMC.timeout
        let driver = makeDriver(smc)
        XCTAssertThrowsError(try driver.setTargets(targets))
        XCTAssertTrue(smc.writeAttempts.isEmpty)
        XCTAssertThrowsError(try driver.restoreAutomatic())
        XCTAssertTrue(driver.needsAutomaticRestore)
        smc.readFailures = [:]
        try driver.restoreAutomatic()
        XCTAssertFalse(driver.needsAutomaticRestore)
    }

    func testAbortBeforeLastFanStopsFurtherControlWrites() {
        let smc = silicon()
        let abort = UnlockAbort()
        smc.didWrite = { key in if key == "F0Tg" { abort.set(true) } }
        let driver = makeDriver(smc, abort: abort)
        XCTAssertThrowsError(try driver.setTargets(targets))
        XCTAssertFalse(smc.writes(to: "F1Md").contains([1]))
        XCTAssertEqual(smc.bytes("F0Md"), [0])
        XCTAssertEqual(smc.bytes("Ftst"), [0])
    }

    func testKnownForceTestCannotDisappearAndClearTargets() throws {
        let smc = silicon()
        let driver = makeDriver(smc)
        try driver.setTargets(targets)
        smc.removeKey("Ftst")
        XCTAssertThrowsError(try driver.restoreAutomatic())
        XCTAssertTrue(driver.needsAutomaticRestore)
        XCTAssertEqual(smc.float("F0Tg"), 3000)
    }

    func testKnownManualModeCannotDisappearAndClearTargets() throws {
        let smc = silicon()
        let driver = makeDriver(smc)
        try driver.setTargets(targets)
        smc.removeKey("F1Md")
        XCTAssertThrowsError(try driver.restoreAutomatic())
        XCTAssertTrue(driver.needsAutomaticRestore)
        XCTAssertEqual(smc.float("F1Tg"), 3200)
        XCTAssertEqual(smc.bytes("F0Md"), [0])
        XCTAssertEqual(smc.bytes("Ftst"), [0])
    }

    func testFloatingRPMDoesNotUseFpe2Ceiling() throws {
        let smc = silicon()
        smc.setKey("F0Mx", withUnsafeBytes(of: Float(18000)) { Array($0) }, type: "flt ")
        let driver = makeDriver(smc)
        try driver.setTargets([0: 17500, 1: 2500])
        XCTAssertEqual(smc.float("F0Tg"), 17500)
        try driver.restoreAutomatic()
        smc.setKey("F0Tg", [0, 0], type: "fpe2")
        let count = smc.writeAttempts.count
        XCTAssertThrowsError(try driver.setTargets(targets))
        XCTAssertEqual(smc.writeAttempts.count, count)
    }

    func testMaskRejectsUnknownWidthAndWaitsForDelayedReadback() throws {
        let smc = FakeSMC.legacyIntel(clock: clock)
        smc.setKey("FS! ", [0, 0, 0], type: "ui16")
        let driver = makeDriver(smc)
        XCTAssertThrowsError(try driver.setTargets(targets))
        XCTAssertTrue(smc.writeAttempts.isEmpty)
        smc.setKey("FS! ", [0x80, 0], type: "ui16")
        smc.writeDelay["FS! "] = 0.5
        try driver.setTargets(targets)
        XCTAssertEqual(smc.bytes("FS! "), [0x80, 3])
        try driver.restoreAutomatic()
        XCTAssertEqual(smc.bytes("FS! "), [0x80, 0])
    }

    func testJournalSeesQuantizedBatchBeforeWritesAndFailureLeavesSMCUntouched() throws {
        let smc = FakeSMC.legacyIntel(clock: clock)
        let driver = makeDriver(smc)
        XCTAssertThrowsError(try driver.setTargets(targets) { _, _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertTrue(smc.writeAttempts.isEmpty)
        var journal: [Int: Float] = [:]
        try driver.setTargets([0: 3500.24, 1: 8000]) { mode, targets in
            XCTAssertTrue(smc.writeAttempts.isEmpty)
            XCTAssertEqual(mode, "FS! ")
            journal = targets
        }
        XCTAssertEqual(journal, [0: 3500.25, 1: 6500])
        XCTAssertEqual(driver.confirmedTargets, journal)
        XCTAssertEqual(driver.confirmedModes, [0: 1, 1: 1])
        try driver.restoreAutomatic()
        XCTAssertEqual(driver.confirmedModes, [0: 0, 1: 0])
    }

    func testRestoreAfterRestartOnlyClearsOwnedBits() throws {
        let smc = FakeSMC.legacyIntel(clock: clock)
        smc.setKey("FS! ", [0x80, 3], type: "ui16")
        let driver = makeDriver(smc)
        try driver.restoreAutomatic(owned: [1], mode: "FS! ")
        XCTAssertEqual(smc.bytes("FS! "), [0x80, 1])
        XCTAssertTrue(smc.writes(to: "F0Tg").isEmpty)
    }

    func testFaultEvidenceSeparatesModeWriteFromReadAndTargetRefusal() {
        for (key, operation, stage) in [("F0Md", "write", "mode"), ("F0Md", "read", "preflight"),
                                         ("F1Tg", "write", "target")] {
            let smc = silicon(forceTest: false)
            if operation == "read" { smc.readFailures[key] = FakeSMC.rejected }
            else { smc.writeFailures[key] = FakeSMC.rejected }
            XCTAssertThrowsError(try makeDriver(smc).setTargets(targets)) { error in
                let failure = (error as? FanHardwareError)?.controlFailure()
                XCTAssertEqual(failure?.operation, operation)
                XCTAssertEqual(failure?.stage, stage)
                XCTAssertEqual(failure?.smcKey, key)
                XCTAssertEqual(failure?.resultCode, FakeSMC.rejected)
            }
        }
    }

    func testWatchdogExpiresOnlyForInFlightCall() {
        let fired = DispatchSemaphore(value: 0)
        let watchdog = HardwareWatchdog(timeout: 0.025) {
            fired.signal()
        }
        watchdog.monitor {}
        XCTAssertEqual(fired.wait(timeout: .now() + 0.05), .timedOut)
        watchdog.monitor {
            XCTAssertEqual(fired.wait(timeout: .now() + 2), .success)
        }
        XCTAssertEqual(fired.wait(timeout: .now() + 0.05), .timedOut)
    }

    func testRevocationDuringReconnectPreventsWriteReplay() {
        let abort = UnlockAbort()
        var writes = 0
        let result = AppleSMCKeyStore.reconnecting({
            writes += 1
            return MACH_SEND_INVALID_DEST
        }, reopen: {
            abort.beginHandBack()
            return 0
        }, allowRetry: { !abort.isSet })
        XCTAssertEqual(result, MACH_SEND_INVALID_DEST)
        XCTAssertEqual(writes, 1)
    }

    func testUndersizedKernelReplyOrWrongPayloadLengthIsRejected() {
        XCTAssertFalse(fanito_smc_valid_reply(79))
        XCTAssertTrue(fanito_smc_valid_reply(80))
        XCTAssertFalse(fanito_smc_valid_reply(81))
        XCTAssertFalse(fanito_smc_valid_size(0))
        XCTAssertTrue(fanito_smc_valid_size(1))
        XCTAssertTrue(fanito_smc_valid_size(32))
        XCTAssertFalse(fanito_smc_valid_size(33))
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
        try makeDriver(smc).setTargets([0: 3000.4, 1: 100])
        XCTAssertEqual(smc.bytes("F0Tg"), withUnsafeBytes(of: Float(3000)) { Array($0) }, "浮点目标只写整转")
        XCTAssertEqual(smc.float("F1Tg"), 1300, "低于最小值要抬到 Mn")
    }

    /// issue #2：M5 Pro 没有 Ftst、用小写模式键，存目标时会量化；百分比算出带小数的转速时不能读回对不上就回滚。
    func testFractionalTargetOnQuantizingSMCIsConfirmed() {
        let fans = [FakeSMC.Fan(minimum: 2_000, maximum: 8_400), FakeSMC.Fan(minimum: 2_000, maximum: 9_072)]
        let smc = FakeSMC.appleSilicon(fans: fans, clock: clock, forceTest: false, modeFormat: "F%dmd")
        smc.storesTarget = { $0.rounded(.down) }
        let driver = makeDriver(smc)
        // 37%：风扇 1 跨度 7072，算出 4616.64
        XCTAssertNoThrow(try driver.setTargets([0: 4_368, 1: 4_616.64]))
        XCTAssertEqual(smc.float("F1Tg"), 4_617)
        XCTAssertEqual(driver.confirmedTargets, [0: 4_368, 1: 4_617])
        XCTAssertEqual(driver.confirmedModes, [0: 1, 1: 1])
    }

    /// SMC 换算后读回带一点浮点误差也算收下，回执报读回的值。
    func testTargetReadBackWithFloatNoiseIsConfirmed() {
        let smc = silicon(forceTest: false)
        smc.storesTarget = { $0 - 0.125 }
        let driver = makeDriver(smc)
        XCTAssertNoThrow(try driver.setTargets(targets))
        XCTAssertEqual(driver.confirmedTargets, [0: 2_999.875, 1: 3_199.875])
    }

    /// 曲线连续调速常常只差一转；新目标还没生效时不能把旧值当成已确认，否则保护拿旧值当基准，生效后误判目标被改。
    func testDelayedTargetOneRPMAwayIsNotConfirmedEarly() throws {
        let smc = silicon(forceTest: false)
        let driver = makeDriver(smc)
        try driver.setTargets(targets)
        smc.writeDelay["F1Tg"] = 0.6
        try driver.setTargets([0: 3_000, 1: 3_201])
        XCTAssertEqual(driver.confirmedTargets, [0: 3_000, 1: 3_201])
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
            guard case FanHardwareError.operation("F0Md", FakeSMC.timeout, _, _) = error else { return XCTFail("\(error)") }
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
            guard case FanHardwareError.operation("F1Tg", FakeSMC.rejected, _, _) = error else { return XCTFail("\(error)") }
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
            guard case FanHardwareError.operation("Ftst", FakeSMC.rejected, _, _) = error else { return XCTFail("\(error)") }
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
            guard case FanHardwareError.operation("Ftst", FakeSMC.timeout, _, _) = error else { return XCTFail("\(error)") }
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
            guard case FanHardwareError.operation("F0Md", FakeSMC.rejected, _, _) = error else { return XCTFail("\(error)") }
        }
    }
}
