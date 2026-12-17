import AppKit
import XCTest
@testable import Fanito

/// 风扇控制器的场景测试：假服务 + 临时偏好存储，不连真实服务、不碰风扇和用户设置。
/// 对短延时保留真实时序，长倒计时通过注入时钟或放行等待来验证。
@MainActor
final class FanControllerTests: XCTestCase {
    /// 测试专用的偏好域，每个测试开始前清空、结束后连文件一起删掉。
    private static let suiteName = "com.seaony.FanitoTests"
    private var defaults: UserDefaults!
    private var helper: FakeHelper!
    private var service: FakeServiceManager!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: Self.suiteName)
        defaults.removePersistentDomain(forName: Self.suiteName)
        helper = FakeHelper()
        service = FakeServiceManager()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: Self.suiteName)
        // 清空后系统还会留下一个空的偏好文件
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Preferences/\(Self.suiteName).plist")
        try? FileManager.default.removeItem(at: file)
    }

    // MARK: - 启动、服务

    func testLateHandshakeCannotReviveExpiredLaunchChoice() async throws {
        defaults.set("manual", forKey: FanPreferenceKey.lastMode)
        let gate = Gate()
        helper.buildGate = gate
        var now = ProcessInfo.processInfo.systemUptime
        let controller = makeController(clock: { now })
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        now += 31
        gate.open()
        try await waitUntil { controller.serviceState != .checking }
        await settle()
        XCTAssertTrue(helper.writes.isEmpty)
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "manual")
    }

    func testAutomaticManualRestoreRequiresValidTemperatureNotPressureAlone() async throws {
        defaults.set("manual", forKey: FanPreferenceKey.lastMode)
        let controller = try await makeReadyController()
        let fans = [fan(0), fan(1)]
        var empty = snapshot(fans: fans)
        empty.thermalFrame?.cpu = nil
        empty.thermalFrame?.gpu = nil
        controller.update(with: empty)
        await settle()
        XCTAssertTrue(helper.writes.isEmpty)
        controller.update(with: snapshot(fans: fans))
        try await waitUntil { controller.phase == .controlled }
        XCTAssertEqual(helper.explicitRequests, [false])
    }

    func testOverheatingCanRaiseSpeedBeforeNextNormalStep() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .builtIn(.strong))
        now += 0.5
        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], celsius: 95))
        await settle()
        XCTAssertEqual(helper.writes.last, [0: 5000, 1: 5000])
    }

    func testReleaseTimeoutAlsoOffersReinstallation() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.balanced))
        helper.queueRestores(FakeFailure.timeout)
        controller.selectAutomatic()
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertEqual(controller.phase, .recoveryRequired)
        guard case .unavailable = controller.serviceState else { return XCTFail("交还超时也应允许重新安装") }
    }

    func testMigrationCannotTrustOldBuildAfterReRegistration() async throws {
        helper.reportedBuild = "obsolete"
        service.needsUpdate = true
        let controller = makeController()
        try await waitUntil { controller.serviceState != .checking }
        XCTAssertEqual(service.reRegistrations, 1)
        XCTAssertEqual(helper.restores, 1)
        guard case .unavailable = controller.serviceState else { return XCTFail("旧版服务不能写入") }
    }

    func testReinstallCannotBypassFailedMigrationRelease() async throws {
        helper.reportedBuild = "obsolete"
        service.needsUpdate = true
        let rejected = HelperClientError(receipt: ControlReceipt(
            requestID: UUID(), phase: .controlled, rejection: .ownedByAnotherSession
        ))
        helper.queueRestores(rejected, FakeFailure.handBackRefused, nil)
        let controller = makeController()
        try await waitUntil { controller.serviceState != .checking }
        XCTAssertEqual(service.reRegistrations, 0)
        controller.installService()
        try await waitUntil { controller.serviceState != .checking }
        XCTAssertEqual(helper.restores, 2)
        XCTAssertEqual(service.reRegistrations, 0)
        guard case .unavailable = controller.serviceState else { return XCTFail("不能绕过交还") }
        service.onReRegister = { [helper, service] in
            service?.needsUpdate = false
            helper?.reportedBuild = FanServiceManager.currentBuild
        }
        controller.installService()
        try await waitUntil { controller.serviceState == .ready }
        XCTAssertEqual(helper.restores, 3)
        XCTAssertEqual(service.reRegistrations, 1)
    }

    func testOnlyForceTestRemainsAfterCrash() async throws {
        defaults.set(true, forKey: "fan.mayHoldFans")
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)], forceTest: true))
        await settle()
        XCTAssertEqual(helper.restores, 1)
        XCTAssertFalse(defaults.bool(forKey: "fan.mayHoldFans"))
    }

    func testOtherSessionOwnsResidualFansAndReleaseMustNotRetryOrPreventQuit() async throws {
        defaults.set(true, forKey: "fan.mayHoldFans")
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let rejected = HelperClientError(receipt: ControlReceipt(
            requestID: UUID(), phase: .controlled, rejection: .ownedByAnotherSession
        ))
        helper.queueRestores(rejected)
        let held = [fan(0, manual: true), fan(1, manual: true)]
        controller.update(with: snapshot(fans: held, forceTest: true))
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertFalse(defaults.bool(forKey: "fan.mayHoldFans"))
        XCTAssertEqual(controller.phase, .released)
        XCTAssertEqual(controller.lastError, rejected.userMessage)
        now += 70
        controller.update(with: snapshot(fans: held, forceTest: true))
        await settle()
        XCTAssertEqual(helper.restores, 1)
        controller.handBackForQuit()
        XCTAssertEqual(helper.restores, 1)
        controller.selectManual()
        try await waitUntil { controller.phase == .controlled }
        XCTAssertEqual(helper.explicitRequests, [true])
    }

    func testOtherSessionDuringQuitDoesNotPromptOrBlockUpdate() async throws {
        defaults.set(true, forKey: "fan.mayHoldFans")
        let controller = try await makeReadyController()
        helper.queueRestores(HelperClientError(receipt: ControlReceipt(
            requestID: UUID(), phase: .controlled, rejection: .ownedByAnotherSession
        )))
        controller.confirmQuitAfterHandBackFailure = { _ in XCTFail("不能代其他会话交还"); return false }
        var allowed: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: false, requiresConfirmation: true) { allowed = $0 }
        try await waitUntil { allowed != nil }
        XCTAssertEqual(allowed, true)
        XCTAssertFalse(defaults.bool(forKey: "fan.mayHoldFans"))
    }

    func testRemovedPresetHasNoCurve() throws {
        let controller = makeController()
        let id = try XCTUnwrap(controller.createPreset())
        controller.deletePreset(id)
        XCTAssertNil(controller.curve(for: id))
    }

    func testLateTemperatureCannotRenewExpiredObservation() async throws {
        var now = ProcessInfo.processInfo.systemUptime
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .builtIn(.balanced))
        now += 31
        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)]))
        await settle()
        XCTAssertEqual(helper.restores, 1)
        XCTAssertEqual(controller.mode, .automatic)
    }

    func testDisabledServiceWithdrawsRunningStateAndWarnsAtQuit() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        service.status = .notRegistered
        controller.refreshServiceStatus()
        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], forceTest: true))
        XCTAssertEqual(controller.activeMode, .automatic)
        XCTAssertNotNil(controller.lastError)
        var warned = false
        controller.confirmQuitAfterHandBackFailure = { _ in warned = true; return false }
        var shouldQuit: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: false) { shouldQuit = $0 }
        try await waitUntil { shouldQuit != nil }
        XCTAssertTrue(warned)
        XCTAssertEqual(shouldQuit, false)
        XCTAssertEqual(helper.restores, 0)
    }

    func testFailedReleaseBlocksNewTargetsAndKeepsWarning() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.quiet))
        helper.queueRestores(FakeFailure.handBackRefused)
        controller.selectAutomatic()
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        controller.dismissError()
        controller.selectManual()
        await settle()
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertNotNil(controller.lastError)
        XCTAssertEqual(controller.activeMode, .automatic)
    }

    func testWriteTimeoutWithdrawsServiceReadiness() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        helper.queueWrites(FakeFailure.timeout)
        controller.selectManual()
        try await waitUntil { helper.writes.count == 1 && !controller.isApplying }
        guard case .unavailable = controller.serviceState else { return XCTFail("超时后应允许重新安装") }
        controller.selectManual()
        XCTAssertEqual(controller.mode, .automatic, "超时结果未知，不能在恢复前排队重写")
        XCTAssertEqual(helper.writes.count, 1)
    }

    /// 启动恢复上次的预设，要等服务确认能连上才下发，下发覆盖所有风扇。
    func testLaunchRestoresSavedPresetOnlyAfterServiceIsVerified() async throws {
        defaults.set("preset:builtin:strong", forKey: FanPreferenceKey.lastMode)
        let verification = Gate()
        helper.buildGate = verification
        let controller = makeController()

        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        await settle()
        XCTAssertEqual(controller.serviceState, .checking)
        XCTAssertTrue(helper.writes.isEmpty, "服务确认可用前不该下发")

        verification.open()
        try await waitUntil { controller.activeMode == .preset(.builtIn(.strong)) }
        XCTAssertEqual(helper.writes.first.map { Set($0.keys) }, [0, 1])
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "preset:builtin:strong")
    }

    /// 等系统批准时选的预设：提示关掉后不再弹出，批准后自动开始。
    func testChoiceMadeWhileAwaitingApprovalStartsOnceApproved() async throws {
        service.status = .requiresApproval
        let controller = makeController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))

        controller.selectPreset(.builtIn(.quiet))
        XCTAssertEqual(controller.mode, .preset(.builtIn(.quiet)))
        XCTAssertNotNil(controller.lastError)
        XCTAssertTrue(helper.writes.isEmpty)

        controller.dismissError()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        XCTAssertNil(controller.lastError, "关掉的提示不该在下一次采样又弹出来")

        service.status = .enabled
        controller.refreshServiceStatus()
        try await waitUntil { controller.activeMode == .preset(.builtIn(.quiet)) }
        XCTAssertEqual(helper.writes.count, 1)
    }

    /// 等批准时选了手动：倒计时从真正生效时才开始，等批准和解锁的时间都不算。
    func testManualCountdownStartsWhenManualTakesEffect() async throws {
        service.status = .requiresApproval
        let controller = makeController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))

        controller.selectManual()
        XCTAssertNil(controller.handBackDeadline, "还没生效就不该开始倒计时")

        let unlock = Gate()
        helper.writeGate = unlock
        service.status = .enabled
        controller.refreshServiceStatus()
        try await waitUntil { helper.writes.count == 1 }
        await settle()
        XCTAssertNil(controller.handBackDeadline, "写入还在解锁、没确认生效，不该开始倒计时")

        unlock.open()
        try await waitUntil { controller.activeMode == .manual }
        XCTAssertNotNil(controller.handBackDeadline)
    }

    /// 明确选了自动就马上记下，下次启动不再接管。
    func testExplicitAutomaticIsSavedImmediately() async throws {
        defaults.set("preset:builtin:strong", forKey: FanPreferenceKey.lastMode)
        service.status = .requiresApproval
        let controller = makeController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))

        controller.selectAutomatic()
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "automatic")
    }

    func testOutgoingApprovalCardCannotInstallService() throws {
        service.status = .requiresApproval
        let controller = makeController()
        let card = FanServiceCard(controller: controller)
        let open = try XCTUnwrap(card.subviews.compactMap { $0 as? PanelButton }.first)
        XCTAssertEqual(card.state, .requiresApproval)
        service.status = .notRegistered
        controller.refreshServiceStatus()
        open.performClick(nil)
        XCTAssertEqual(controller.serviceState, .notInstalled)
        XCTAssertFalse(service.openedSettings)
    }

    func testInstallationFailureThenApprovalDoesNotStartDeletedPreset() async throws {
        service.status = .notRegistered
        let controller = makeController()
        service.registrationError = CocoaError(.fileWriteNoPermission)
        controller.installService()
        XCTAssertEqual(controller.serviceState, .notInstalled)
        XCTAssertNotNil(controller.lastError)
        XCTAssertFalse(service.openedSettings)

        service.registrationError = nil
        service.registrationResult = .requiresApproval
        controller.installService()
        XCTAssertEqual(controller.serviceState, .requiresApproval)
        XCTAssertTrue(service.openedSettings)
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        let id = try XCTUnwrap(controller.createPreset())
        controller.selectPreset(id)
        controller.deletePreset(id)
        service.status = .enabled
        controller.refreshServiceStatus()
        try await waitUntil { controller.serviceState == .ready }
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertTrue(helper.writes.isEmpty)
    }

    func testOutdatedServiceMigratesOnlyOnceBeforeLaunchRestore() async throws {
        defaults.set("manual", forKey: FanPreferenceKey.lastMode)
        service.needsUpdate = true
        let controller = makeController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { controller.activeMode == .manual }
        XCTAssertEqual(service.reRegistrations, 1)
        XCTAssertEqual(helper.writes, [[0: 3100, 1: 3100]])
    }

    /// 升级后旧服务进程还在、或服务登记在别的副本上，连接会以中断、失效或签名不符（4102）被拒；
    /// 都要按注册记录静默重装并恢复上次模式。1.5.0、1.5.1 只认中断，升级后直接报不可用。
    func testRejectedOldServiceMigratesBeforeRestoringTargets() async throws {
        for code in [NSXPCConnectionCodeSigningRequirementFailure, NSXPCConnectionInvalid, NSXPCConnectionInterrupted] {
            helper = FakeHelper()
            service = FakeServiceManager()
            defaults.set("manual", forKey: FanPreferenceKey.lastMode)
            service.needsUpdate = true
            helper.buildError = HelperClientError(message: "rejected", isConnectionFailure: true,
                                                  underlying: NSError(domain: NSCocoaErrorDomain, code: code))
            service.onReRegister = { [helper] in helper?.buildError = nil }
            let controller = makeController()
            controller.update(with: snapshot(fans: [fan(0), fan(1)]))
            try await waitUntil { controller.serviceState != .checking }
            XCTAssertEqual(service.reRegistrations, 1, "错误码 \(code) 应自动重装")
            XCTAssertEqual(controller.serviceState, .ready, "错误码 \(code)")
            try await waitUntil { controller.activeMode == .manual }
            XCTAssertEqual(helper.writes, [[0: 3100, 1: 3100]], "错误码 \(code)")
        }
    }

    func testInterruptedMigrationDoesNotLoop() async throws {
        service.needsUpdate = true
        helper.buildError = FakeFailure.interrupted
        let controller = makeController()
        try await waitUntil { controller.serviceState != .checking }
        controller.refreshServiceStatus()
        try await waitUntil { controller.serviceState != .checking }
        XCTAssertEqual(service.reRegistrations, 1)
        guard case .unavailable = controller.serviceState else { return XCTFail("应保留重装入口") }
        XCTAssertTrue(helper.writes.isEmpty)
    }

    func testInterruptionAfterServiceDisabledDoesNotReinstall() async throws {
        service.needsUpdate = true
        helper.buildError = FakeFailure.interrupted
        let gate = Gate()
        helper.buildGate = gate
        let controller = makeController()
        service.status = .requiresApproval
        gate.open()
        try await waitUntil { controller.serviceState != .checking }
        XCTAssertEqual(service.reRegistrations, 0)
        XCTAssertEqual(controller.serviceState, .requiresApproval)
    }

    func testServiceTimeoutDoesNotTriggerMigration() async throws {
        service.needsUpdate = true
        helper.buildError = HelperClientError(message: "timeout", isConnectionFailure: true, isTimeout: true)
        let controller = makeController()
        try await waitUntil { controller.serviceState != .checking }
        XCTAssertEqual(service.reRegistrations, 0)
        guard case .unavailable = controller.serviceState else { return XCTFail("应显示超时") }
    }

    func testDisconnectedServiceReinstallsAndReappliesTarget() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        helper.buildError = FakeFailure.interrupted
        helper.onConnectionReset?()
        try await waitUntil {
            if case .unavailable = controller.serviceState { return true }
            return false
        }
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertEqual(service.reRegistrations, 0)
        helper.buildError = nil
        controller.installService()
        try await waitUntil { helper.writes.count == 2 && !controller.isApplying }
        XCTAssertEqual(service.reRegistrations, 1)
        XCTAssertEqual(controller.serviceState, .ready)
        XCTAssertEqual(helper.writes.first, helper.writes.last)
        XCTAssertEqual(helper.restores, 1, "服务恢复可达后，重装前必须先交还")
    }

    func testLaunchTimeoutPreservesChoiceButDoesNotStartLater() async throws {
        defaults.set("preset:builtin:quiet", forKey: FanPreferenceKey.lastMode)
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: snapshot(fans: []))
        XCTAssertEqual(controller.mode, .preset(.builtIn(.quiet)))
        now += 30
        var cold = snapshot(fans: [fan(0), fan(1)])
        cold.thermalFrame = nil
        cold.power.cpuTemperatureCelsius = nil
        cold.power.gpuTemperatureCelsius = nil
        controller.update(with: cold)
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNotNil(controller.lastError)
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "preset:builtin:quiet")
        XCTAssertTrue(helper.writes.isEmpty)
    }

    // MARK: - 手动转速与预设存储

    func testManualReadoutsAdjustTogetherOrSeparatelyWithoutChangingTheTimer() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1, maximum: 6200)]))
        controller.setManualPercent(100)
        controller.automaticRestoreDuration = .never
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual }
        let section = FanControlSection(fanController: controller)
        defer { section.refresh(active: false) }
        section.refresh(active: true)
        let cards = section.subviews.compactMap { $0 as? FanReadoutCard }
        let sliders = cards.flatMap(\.subviews).compactMap { $0 as? NSSlider }
        XCTAssertEqual(sliders.map(\.doubleValue), [100, 100])
        guard sliders.count == 2 else { return }
        let link = try XCTUnwrap(section.subviews.compactMap { $0 as? PanelButton }.first)
        XCTAssertFalse(link.isHidden)
        let linkedIcon = try XCTUnwrap(link.image)
        XCTAssertTrue(sliders.allSatisfy { !$0.isHidden })
        func adjustRight(_ percent: Double) {
            sliders[1].doubleValue = percent
            sliders[1].sendAction(sliders[1].action, to: sliders[1].target)
            section.refresh(active: true)
        }
        adjustRight(51)
        try await waitUntil { self.helper.writes.last == [0: 3138, 1: 3750] }
        XCTAssertEqual(sliders.map(\.doubleValue), [51, 51])
        XCTAssertTrue(cards[0].accessibilityLabel()?.contains("51%") == true)
        link.performClick(nil)
        section.refresh(active: true)
        XCTAssertFalse(controller.syncManualFans)
        XCTAssertFalse(link.image === linkedIcon)
        adjustRight(0)
        try await waitUntil { self.helper.writes.last == [0: 3138, 1: 1200] }
        XCTAssertEqual(sliders.map(\.doubleValue), [51, 0])
        link.performClick(nil)
        section.refresh(active: true)
        XCTAssertEqual(sliders.map(\.doubleValue), [51, 51])
        try await waitUntil { !controller.isApplying }
        controller.automaticRestoreDuration = .oneHour
        let deadline = try XCTUnwrap(controller.handBackDeadline)
        section.refresh(active: true)
        XCTAssertEqual(controller.handBackDeadline, deadline)
        XCTAssertEqual(section.subviews.compactMap { $0 as? PanelSegments }.count, 1)
        controller.selectAutomatic()
        section.refresh(active: true)
        XCTAssertTrue(link.isHidden)
        XCTAssertTrue(sliders.allSatisfy(\.isHidden))
    }

    func testManualDragPreviewsBothFansAndCommitsOnlyOnRelease() async throws {
        let controller = try await makeReadyController()
        let sample = snapshot(fans: [
            FanUsage(index: 0, name: "Left fan", revolutionsPerMinute: 2000, minimumRPM: 1200, maximumRPM: 5000),
            FanUsage(index: 1, name: "Right fan", revolutionsPerMinute: 2000, minimumRPM: 1200, maximumRPM: 6200)
        ])
        controller.update(with: sample)
        controller.setManualPercent(100)
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual && !controller.isApplying }
        let section = FanControlSection(fanController: controller)
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 160),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = try XCTUnwrap(window.contentView)
        host.addSubview(section)
        section.setFrameOrigin(NSPoint(x: 16, y: 16))
        section.refresh(active: true)
        defer { section.refresh(active: false) }
        let cards = section.subviews.compactMap { $0 as? FanReadoutCard }
        let sliders = cards.flatMap(\.subviews).compactMap { $0 as? NSSlider }
        let slider = try XCTUnwrap(sliders.last)
        host.layoutSubtreeIfNeeded()
        let center = slider.convert(NSPoint(x: slider.bounds.midX, y: slider.bounds.midY), to: host)
        XCTAssertTrue(host.hitTest(center) === slider)
        let writes = helper.writes.count
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            let point = slider.convert(NSPoint(x: x, y: slider.bounds.midY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                    clickCount: 1, pressure: 1))
        }
        slider.mouseDown(with: try event(.leftMouseDown, x: slider.bounds.width - 1))
        slider.mouseDragged(with: try event(.leftMouseDragged, x: slider.bounds.width / 2))
        section.refresh(active: true)
        XCTAssertEqual(sliders.map(\.doubleValue), [50, 50])
        XCTAssertEqual(controller.manualPercent, 100)
        XCTAssertEqual(helper.writes.count, writes)
        XCTAssertTrue(cards.first?.accessibilityLabel()?.contains("3100") == true)
        XCTAssertTrue(cards.last?.accessibilityLabel()?.contains("3700") == true)
        slider.mouseUp(with: try event(.leftMouseUp, x: slider.bounds.width / 2))
        try await waitUntil { self.helper.writes.last == [0: 3100, 1: 3700] }
        XCTAssertEqual(helper.writes.count, writes + 1)
    }

    func testIndependentSpeedsSurviveRelaunchAndResyncToFirstFan() async throws {
        let first = try await makeReadyController()
        let sample = snapshot(fans: [fan(0), fan(1, maximum: 6200)])
        first.update(with: sample)
        first.automaticRestoreDuration = .never
        first.setSyncManualFans(false)
        first.setManualPercent(25)
        first.setManualPercent(110, forFan: 1)
        first.selectManual()
        try await waitUntil { first.activeMode == .manual }
        XCTAssertEqual(helper.writes.last, [0: 2150, 1: 6200])
        first.handBackForQuit()

        let restored = try await makeReadyController()
        restored.update(with: sample)
        try await waitUntil { restored.activeMode == .manual }
        XCTAssertFalse(restored.syncManualFans)
        XCTAssertEqual(restored.manualPercent(forFan: 1), 100)
        XCTAssertNil(restored.handBackDeadline)
        XCTAssertEqual(helper.writes.last, [0: 2150, 1: 6200])
        restored.setSyncManualFans(true)
        try await waitUntil { !restored.isApplying }
        XCTAssertEqual(helper.writes.last, [0: 2150, 1: 2450])
        restored.launchBehavior = .handBackToSystem
        restored.handBackForQuit()
        let automatic = try await makeReadyController()
        automatic.update(with: sample)
        XCTAssertEqual(automatic.mode, .automatic)
        XCTAssertEqual(helper.writes.count, 3)
        XCTAssertEqual(helper.restores, 2)
    }

    func testTimedManualControlHandsBackOnlyWhenDeadlineFires() async throws {
        let expiry = Gate()
        defer { expiry.open() }
        var delays: [TimeInterval] = []
        let controller = FanController(helper: helper, serviceManager: service, defaults: defaults, sleep: { delay in
            delays.append(delay)
            await expiry.wait()
        })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.automaticRestoreDuration = .fifteenMinutes
        controller.selectManual()
        try await waitUntil { !delays.isEmpty }
        XCTAssertEqual(delays, [900])
        XCTAssertEqual(controller.activeMode, .manual)
        XCTAssertEqual(helper.restores, 0)
        expiry.open()
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertNil(controller.handBackDeadline)
        XCTAssertEqual(controller.activeMode, .automatic)
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "automatic")
    }

    func testCustomCurveRestoresByIDAndDeletionHandsBack() async throws {
        let first = try await makeReadyController()
        let id = try XCTUnwrap(first.createPreset())
        XCTAssertNil(first.createPreset())
        XCTAssertNil(first.renamePreset(id, to: " 夜间 "))
        first.updateCurve(BuiltInCoolingPreset.strong.factoryCurve, for: id)
        try await engage(first, id)
        first.handBackForQuit()
        let restored = try await makeReadyController()
        restored.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { restored.activeMode == .preset(id) }
        XCTAssertEqual(restored.presets.first(where: { $0.isRunning })?.title, "夜间")
        XCTAssertEqual(helper.writes.last, [0: 2234.6094, 1: 2234.6094])
        XCTAssertFalse(restored.hasFactoryCurve(id))
        restored.resetToFactory(id)
        try await waitUntil { !restored.isApplying }
        XCTAssertTrue(restored.hasFactoryCurve(id))
        XCTAssertEqual(restored.curve(for: id), BuiltInCoolingPreset.balanced.factoryCurve)
        restored.deletePreset(id)
        try await waitUntil { restored.phase == .released }
        XCTAssertEqual(helper.restores, 2)
        XCTAssertTrue(CustomCoolingPresetStore.load(defaults: defaults).isEmpty)
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "automatic")
    }

    func testMissingSensorCannotOverrideManualControl() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual }
        let id = CoolingPresetID.builtIn(.quiet)
        var curve = try XCTUnwrap(controller.curve(for: id))
        curve.sensor = .ssd
        controller.updateCurve(curve, for: id)
        XCTAssertNil(controller.outputPercent(for: id))
        controller.selectPreset(id)
        XCTAssertEqual(controller.mode, .manual)
        XCTAssertNotNil(controller.lastError)
        XCTAssertEqual(helper.writes.count, 1)
        let restored = makeController()
        XCTAssertEqual(restored.curve(for: id)?.sensor, .ssd)
        restored.resetToFactory(id)
        XCTAssertEqual(restored.curve(for: id)?.sensor, .maxChip)
    }

    // MARK: - 读数不全

    /// 第一次采样少了一只风扇：等完整读数再下发，不算失败、不放弃选择。
    func testIncompleteFanSampleWaitsInsteadOfFailing() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0)]))

        controller.selectPreset(.builtIn(.balanced))
        await settle()
        XCTAssertTrue(helper.writes.isEmpty, "缺风扇时不该下发")
        XCTAssertEqual(controller.mode, .preset(.builtIn(.balanced)))
        XCTAssertNil(controller.lastError)

        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { helper.writes.count == 1 }
        XCTAssertEqual(Set(helper.writes[0].keys), [0, 1])
    }

    /// 运行中某只风扇的转速范围偶尔一次没读到：不当成写入失败，「运行中」保持。
    func testOneMissedRangeReadingKeepsPresetRunning() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.balanced))
        let writes = helper.writes.count

        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true, maximum: nil)]))
        await settle()
        XCTAssertEqual(controller.activeMode, .preset(.builtIn(.balanced)))
        XCTAssertEqual(helper.writes.count, writes)
        XCTAssertNil(controller.lastError)
    }

    // MARK: - 调速

    /// 改运行中预设的曲线：马上按新曲线下发。
    func testEditingRunningCurveSendsNewTargets() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.balanced))
        let writes = helper.writes.count

        var curve = try XCTUnwrap(controller.curve(for: .builtIn(.balanced)))
        curve.points = curve.points.map { FanCurvePoint(id: $0.id, celsius: $0.celsius, percent: 100) }
        controller.updateCurve(curve, for: .builtIn(.balanced))

        try await waitUntil { helper.writes.count == writes + 1 }
        XCTAssertEqual(Double(helper.writes.last?[0] ?? 0), Self.maximumRPM, accuracy: 1)
        XCTAssertEqual(Double(helper.writes.last?[1] ?? 0), Self.maximumRPM, accuracy: 1)
    }

    /// 睡前刚选的预设，醒来后重新下发失败一次不放弃（按恢复策略重试）。
    func testWakeReapplyRetriesInsteadOfGivingUp() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        let unlock = Gate()
        helper.writeGate = unlock
        controller.selectPreset(.builtIn(.balanced))
        try await waitUntil { helper.writes.count == 1 }

        controller.handlePowerEvent(.willSleep)
        helper.queueWrites(FakeFailure.sleeping)
        helper.writeGate = nil
        unlock.open()
        await settle()

        helper.queueWrites(FakeFailure.smc)
        controller.handlePowerEvent(.didWake(.full))
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil(timeout: 10) { controller.activeMode == .preset(.builtIn(.balanced)) }
        XCTAssertEqual(controller.mode, .preset(.builtIn(.balanced)))
        XCTAssertEqual(helper.writes.count, 3)
        XCTAssertNil(controller.lastError)
    }

    func testUnchangedCurveDoesNotRewriteOrSave() async throws {
        let controller = try await makeReadyController()
        let id = CoolingPresetID.builtIn(.balanced)
        try await engage(controller, id)
        let writes = helper.writes
        controller.updateCurve(try XCTUnwrap(controller.curve(for: id)), for: id)
        await settle()
        XCTAssertEqual(helper.writes, writes)
        XCTAssertNil(defaults.data(forKey: FanPreferenceKey.builtInCurves))
    }

    func testWakeRequiresFreshTemperature() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        let old = snapshot(fans: [fan(0), fan(1)], celsius: 35)
        let writes = helper.writes.count
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.full))
        controller.update(with: old)
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertEqual(helper.writes.count, writes)
        controller.update(with: snapshot(fans: [fan(0), fan(1)], celsius: 85))
        try await waitUntil { helper.writes.count > writes }
        XCTAssertEqual(helper.writes.last?[0], Float(Self.maximumRPM))
    }

    /// DarkWake 期间收的温度，完全唤醒后不能拿来重新接管风扇，要等完全唤醒后的新读数。
    func testFullWakeDiscardsDarkWakeTemperature() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        let writes = helper.writes.count
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.dark))
        controller.update(with: snapshot(fans: [fan(0), fan(1)], celsius: 35))
        controller.handlePowerEvent(.didWake(.full))
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertEqual(helper.writes.count, writes)
        controller.update(with: snapshot(fans: [fan(0), fan(1)], celsius: 85))
        try await waitUntil { helper.writes.count > writes }
        XCTAssertEqual(helper.writes.last?[0], Float(Self.maximumRPM))
    }

    func testMissingTemperatureUsesElapsedTimeAtFiveSecondIntervals() async throws {
        var now = ProcessInfo.processInfo.systemUptime
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .builtIn(.balanced))
        for step in 1...6 {
            XCTAssertEqual(controller.mode, .preset(.builtIn(.balanced)))
            now += 5
            var missing = snapshot(fans: [fan(0, manual: true), fan(1, manual: true)])
            missing.thermalFrame?.cpu = nil
            missing.thermalFrame?.gpu = nil
            missing.power.cpuTemperatureCelsius = nil
            missing.power.gpuTemperatureCelsius = nil
            controller.update(with: missing)
            if step < 6 { try await waitUntil { helper.renewals.count == step } }
        }
        XCTAssertEqual(controller.mode, .automatic)
        try await waitUntil { helper.restores == 1 }
    }

    func testPausedManualDurationChangeUsesNewSetting() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectManual()
        try await waitUntil { controller.handBackDeadline != nil }
        service.status = .requiresApproval
        controller.refreshServiceStatus()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        XCTAssertNil(controller.handBackDeadline)
        controller.automaticRestoreDuration = .fifteenMinutes
        service.status = .enabled
        controller.refreshServiceStatus()
        try await waitUntil { controller.handBackDeadline != nil }
        XCTAssertEqual(try XCTUnwrap(controller.handBackDeadline).timeIntervalSinceNow, 900, accuracy: 1)
    }

    func testModeNamesAreReservedInBothLanguages() throws {
        let controller = makeController()
        let id = try XCTUnwrap(controller.createPreset())
        for name in ["Auto", " manual ", "自动", "手动", "Balanced", "均衡"] {
            XCTAssertNotNil(controller.renamePreset(id, to: name))
        }
        XCTAssertNil(controller.renamePreset(id, to: "夜间"))
    }

    func testExistingCustomModeNameIsDisambiguatedWithoutChangingStorage() throws {
        let old = CustomCoolingPreset(name: "Auto", curve: BuiltInCoolingPreset.balanced.factoryCurve)
        CustomCoolingPresetStore.save([old], defaults: defaults)
        let controller = makeController()
        let preset = try XCTUnwrap(controller.presets.first { !$0.isBuiltIn })
        XCTAssertNotEqual(preset.modeTitle, "Auto")
        XCTAssertEqual(preset.title, "Auto")
        XCTAssertEqual(CustomCoolingPresetStore.load(defaults: defaults).first?.name, "Auto")
    }

    func testCachedTemperatureDoesNotExtendDeadlineWhileWriteIsPending() async throws {
        var now = ProcessInfo.processInfo.systemUptime
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let gate = Gate()
        defer { gate.open() }
        helper.writeGate = gate
        var sample = snapshot(fans: [fan(0), fan(1)])
        controller.update(with: sample)
        controller.selectPreset(.builtIn(.balanced))
        try await waitUntil { helper.writes.count == 1 }
        sample.didSampleChip = false
        now += 29
        controller.update(with: sample)
        XCTAssertEqual(controller.mode, .preset(.builtIn(.balanced)))
        now += 1
        controller.update(with: sample)
        XCTAssertEqual(controller.mode, .automatic)
        try await waitUntil { helper.restores == 1 }
    }

    // MARK: - 写入失败与接管丢失

    func testUserWriteFailureHandsBackWithoutRetry() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        helper.queueWrites(FakeFailure.smc)
        controller.selectManual()
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertFalse(controller.isControlling)
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertTrue(controller.lastError?.contains("F0Tg") == true)
        XCTAssertNil(controller.handBackDeadline)
        XCTAssertFalse(defaults.bool(forKey: "fan.mayHoldFans"))
    }

    func testPeriodicWriteRetriesAreBoundedAndCannotRunEarly() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .builtIn(.strong))
        helper.queueWrites(FakeFailure.smc, FakeFailure.smc, FakeFailure.smc, FakeFailure.smc, FakeFailure.smc)
        let hot = snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], celsius: 80)
        for attempt in 1...5 {
            now += 1
            controller.update(with: snapshot(fans: hot.power.fans, celsius: 80))
            XCTAssertFalse(controller.isApplying)
            now += 1
            controller.update(with: snapshot(fans: hot.power.fans, celsius: 80))
            try await waitUntil { helper.writes.count == attempt + 1 && !controller.isApplying }
            XCTAssertEqual(helper.restores, attempt == 5 ? 1 : 0)
        }
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNotNil(controller.lastError)
    }

    func testLockoutBacksOffAndResumesOriginalManualSpeed() async throws {
        let first = Gate()
        let second = Gate()
        defer { first.open(); second.open() }
        var delays: [TimeInterval] = []
        let controller = FanController(helper: helper, serviceManager: service, defaults: defaults, sleep: { delay in
            delays.append(delay)
            if delays.count == 1 { await first.wait() } else { await second.wait() }
        })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.automaticRestoreDuration = .never
        controller.setManualPercent(75)
        helper.queueWrites(FakeFailure.lockout, FakeFailure.lockout, nil)
        controller.selectManual()
        try await waitUntil { helper.restores == 1 && !controller.isApplying && delays.count == 1 }
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNotNil(controller.lastError)
        first.open()
        try await waitUntil { helper.restores == 2 && !controller.isApplying && delays.count == 2 }
        XCTAssertEqual(delays, [30, 60])
        second.open()
        try await waitUntil { controller.activeMode == .manual }
        XCTAssertEqual(helper.writes, Array(repeating: [0: 4050, 1: 4050], count: 3))
        XCTAssertNil(controller.lastError)
    }

    func testSupersededWriteFailureCannotCancelNewSpeed() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        let gate = Gate()
        defer { gate.open() }
        helper.writeGate = gate
        helper.queueWrites(FakeFailure.smc, nil)
        controller.selectManual()
        try await waitUntil { helper.writes.count == 1 }
        controller.setManualPercent(75)
        controller.setManualPercent(100)
        gate.open()
        try await waitUntil { controller.activeMode == .manual && !controller.isApplying }
        XCTAssertEqual(helper.writes, [[0: 3100, 1: 3100], [0: 5000, 1: 5000]])
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(helper.restores, 0)
    }

    func testDriftWaitsForGracePeriodAndStopsAfterThreeRepairs() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: snapshot(fans: [fan(0), fan(1, manual: true)]))
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual }
        now += 4
        controller.update(with: snapshot(fans: [fan(0), fan(1, manual: true)]))
        XCTAssertFalse(controller.isApplying)
        now += 1
        for count in 2...4 {
            controller.update(with: snapshot(fans: [fan(0), fan(1, manual: true)]))
            try await waitUntil { helper.writes.count == count && !controller.isApplying }
            now += 5
        }
        controller.update(with: snapshot(fans: [fan(0), fan(1, manual: true)]))
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertEqual(helper.writes.count, 4)
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNotNil(controller.lastError)
    }

    func testPersistentMissingFanWarnsBeforeTakeoverAndHandsBackAfterTakeover() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let incomplete = snapshot(fans: [fan(0)])
        controller.update(with: incomplete)
        controller.selectManual()
        now += 10
        controller.update(with: incomplete)
        XCTAssertNotNil(controller.lastError)
        XCTAssertTrue(helper.writes.isEmpty)
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { controller.activeMode == .manual }
        XCTAssertNil(controller.lastError)
        controller.update(with: snapshot(fans: [fan(0)]))
        now += 30
        controller.update(with: snapshot(fans: [fan(0)]))
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertEqual(helper.writes.count, 1)
    }

    // MARK: - 交还

    func testServiceOffRequiresAllModesAndClearedForceTestToConfirmHandBack() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.balanced))
        service.status = .notRegistered
        controller.selectAutomatic()
        XCTAssertEqual(controller.phase, .recoveryRequired)
        XCTAssertNotNil(controller.lastError)
        for sample in [
            snapshot(fans: [fan(0)]),
            snapshot(fans: [fan(0), fan(1, manual: nil)]),
            snapshot(fans: [fan(0), fan(1)], forceTest: true),
            snapshot(fans: [fan(0), fan(1)], forceTest: nil),
        ] {
            controller.update(with: sample)
            XCTAssertEqual(controller.phase, .recoveryRequired)
        }
        controller.update(with: snapshot(fans: [fan(0), fan(1)], forceTest: false))
        XCTAssertFalse(controller.isControlling)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(helper.restores, 0)
    }

    func testExhaustedHandBackRetriesContinueAtLowFrequency() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .builtIn(.quiet))
        let held = snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], forceTest: true)
        let failure = FakeFailure.handBackRefused
        helper.queueRestores(failure, failure, failure, failure, failure)
        controller.selectAutomatic()
        for attempt in 1...5 {
            try await waitUntil { helper.restores == attempt && !controller.isApplying }
            now += 5
            controller.update(with: held)
        }
        XCTAssertFalse(controller.isApplying)
        XCTAssertEqual(controller.phase, .recoveryRequired)
        XCTAssertNotNil(controller.lastError)
        now += 60
        controller.update(with: held)
        try await waitUntil { controller.phase == .released }
        XCTAssertEqual(helper.restores, 6)
        XCTAssertNil(controller.lastError)
    }

    func testShutdownDoesNotBlockOrClearOwnershipAfterFailedRestore() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        helper.queueRestores(FakeFailure.handBackRefused)
        var shouldQuit: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: true) { shouldQuit = $0 }
        try await waitUntil { shouldQuit != nil }
        XCTAssertEqual(shouldQuit, true)
        controller.handBackForQuit()
        XCTAssertEqual(helper.restores, 1)
        XCTAssertTrue(defaults.bool(forKey: "fan.mayHoldFans"))
    }

    /// 写入还卡在解锁时点「自动」：交还马上发出去，不等写入做完。
    func testHandBackPreemptsWriteStillUnlocking() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        let unlock = Gate()
        helper.writeGate = unlock
        controller.selectPreset(.builtIn(.balanced))
        try await waitUntil { helper.writes.count == 1 }

        controller.selectAutomatic()
        try await waitUntil { helper.restores == 1 }

        // 服务收到交还后中止解锁，这笔写入以「中止」失败收场
        helper.queueWrites(FakeFailure.sleeping)
        unlock.open()
        try await waitUntil { !controller.isApplying }
        XCTAssertEqual(controller.activeMode, .automatic)
        XCTAssertFalse(controller.isControlling)
        XCTAssertNil(controller.lastError)
    }

    /// 交还失败时仍按接管中显示，退避结束再重试。
    func testFailedHandBackRetriesAndClearsNotice() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual }

        helper.queueRestores(FakeFailure.handBackRefused, nil)
        controller.selectAutomatic()
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertNotNil(controller.lastError)
        XCTAssertEqual(controller.phase, .recoveryRequired)

        let sample = snapshot(fans: [fan(0, manual: true), fan(1, manual: true)])
        now += 4
        controller.update(with: sample)
        XCTAssertFalse(controller.isApplying)
        now += 1
        controller.update(with: sample)
        try await waitUntil { helper.restores == 2 && !controller.isApplying }
        XCTAssertNil(controller.lastError)
        XCTAssertFalse(controller.isControlling)
    }

    /// 上次运行留下的手动：启动后交还；交还失败时不说 macOS 在调节，之后采样确认已交还就撤掉提示。
    func testLeftoverManualFromLastRunIsHandedBack() async throws {
        defaults.set(true, forKey: "fan.mayHoldFans")
        let controller = try await makeReadyController()
        helper.queueRestores(FakeFailure.handBackRefused)

        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], forceTest: true))
        try await waitUntil { helper.restores == 1 && !controller.isApplying }
        XCTAssertEqual(controller.phase, .recoveryRequired, "没交还成功时不能说 macOS 在调节")
        XCTAssertNotNil(controller.lastError)

        controller.update(with: snapshot(fans: [fan(0), fan(1)], forceTest: false))
        try await waitUntil(timeout: 10) { controller.phase == .released }
        XCTAssertNil(controller.lastError)
        XCTAssertFalse(defaults.bool(forKey: "fan.mayHoldFans"))
    }

    /// 手动倒计时中服务被关、风扇被交还：倒计时暂停，服务恢复后接着剩余时间走，不丢掉手动。
    func testManualCountdownPausesWhileServiceIsOff() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual }
        // 先走掉一段，重新计满和接着走才分得出来
        try await Task.sleep(for: .milliseconds(1500))
        let remainingBeforePause = try XCTUnwrap(controller.handBackDeadline).timeIntervalSinceNow

        service.status = .requiresApproval
        controller.refreshServiceStatus()
        controller.update(with: snapshot(fans: [fan(0), fan(1)], forceTest: false))
        XCTAssertNil(controller.handBackDeadline, "风扇已交还，倒计时应暂停")
        XCTAssertEqual(controller.mode, .manual)
        // 服务关着的这段不该算进手动时长
        try await Task.sleep(for: .milliseconds(1500))

        service.status = .enabled
        controller.refreshServiceStatus()
        try await waitUntil { controller.activeMode == .manual && controller.handBackDeadline != nil }
        let remainingAfterResume = try XCTUnwrap(controller.handBackDeadline).timeIntervalSinceNow
        XCTAssertEqual(remainingAfterResume, remainingBeforePause, accuracy: 0.5, "应接着暂停前的剩余时间走")
    }

    /// 正常退出：交还成功后放行。
    func testQuitHandsBackBeforeTerminating() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.balanced))

        var shouldQuit: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: false) { shouldQuit = $0 }
        try await waitUntil { shouldQuit != nil }
        XCTAssertEqual(shouldQuit, true)
        XCTAssertEqual(helper.restores, 1)
        XCTAssertFalse(controller.isControlling)
    }

    // MARK: - 临时位置（DMG、App Translocation）

    /// 在临时位置运行时不注册服务、不记已注册路径，面板改为提示先拖进「应用程序」。
    func testTemporaryLocationNeverRegistersOrRemembersPath() async throws {
        service.status = .notRegistered
        service.runsFromTemporaryLocation = true
        let controller = makeController()
        controller.installService()
        await settle()
        XCTAssertEqual(service.registerCalls, 0)
        XCTAssertEqual(service.markedRegistered, 0)
        XCTAssertEqual(controller.serviceState, .needsApplicationsFolder)
        XCTAssertNil(controller.lastError)
    }

    /// 服务构建号一致、本次又在临时位置：照旧可用，但不重新注册，也不改已存路径。
    func testTemporaryLocationWithMatchingServiceBuildStaysReady() async throws {
        service.runsFromTemporaryLocation = true
        let controller = makeController()
        try await waitUntil { controller.serviceState == .ready }
        XCTAssertEqual(service.reRegistrations, 0)
        XCTAssertEqual(service.registerCalls, 0)
        XCTAssertEqual(service.markedRegistered, 0)
    }

    /// 临时位置启动、上次模式不是自动：马上放弃恢复，回到自动，不覆盖保存的上次模式，也不弹错误卡片。
    func testTemporaryLocationAbandonsLaunchRestoreImmediately() async throws {
        defaults.set("preset:builtin:strong", forKey: FanPreferenceKey.lastMode)
        service.status = .notRegistered
        service.runsFromTemporaryLocation = true
        let controller = makeController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        XCTAssertEqual(controller.serviceState, .needsApplicationsFolder)
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "preset:builtin:strong")
        // 之后再来采样也不会重新卡在旧预设上
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNil(controller.lastError)
        XCTAssertTrue(helper.writes.isEmpty)
    }

    /// 临时位置里服务已启用、而且是「应用程序」里那份注册的（已存路径不同，真实实现会要求重装），
    /// 但服务构建号和本 App 一致：照样可用，不能只因为路径不同就拦下。
    func testTemporaryLocationWithOtherRegisteredPathButMatchingBuildStaysReady() async throws {
        service.runsFromTemporaryLocation = true
        service.needsUpdate = true
        let controller = makeController()
        try await waitUntil { controller.serviceState == .ready }
        XCTAssertEqual(service.reRegistrations, 0)
        XCTAssertEqual(service.markedRegistered, 0)
    }

    /// 临时位置里服务已启用、但构建号和本 App 不一致：不能当作可用。
    func testTemporaryLocationWithMismatchedServiceBuildIsNotReady() async throws {
        service.runsFromTemporaryLocation = true
        service.needsUpdate = true
        helper.reportedBuild = "2"
        let controller = makeController()
        try await waitUntil { controller.serviceState == .needsApplicationsFolder }
        await settle()
        XCTAssertEqual(controller.serviceState, .needsApplicationsFolder)
        XCTAssertEqual(service.reRegistrations, 0)
        XCTAssertEqual(service.markedRegistered, 0)
    }

    /// 临时位置、服务构建号不一致，且有效采样比版本查询的回复先到：启动恢复已经结束，
    /// 查到不一致后也要放弃那个跑不起来的预设，回到自动，不覆盖保存的上次模式。
    func testTemporaryLocationAbandonsRestoredPresetWhenBuildCheckFinishesLate() async throws {
        defaults.set("preset:builtin:strong", forKey: FanPreferenceKey.lastMode)
        service.runsFromTemporaryLocation = true
        helper.reportedBuild = "2"
        let verification = Gate()
        helper.buildGate = verification
        let controller = makeController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        await settle()
        verification.open()
        try await waitUntil { controller.serviceState == .needsApplicationsFolder }
        await settle()
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "preset:builtin:strong")
        XCTAssertTrue(helper.writes.isEmpty)
    }

    /// 临时位置、服务已注册但构建号不一致时选模式：说明原因，不改模式、不下发。
    func testTemporaryLocationWithMismatchedBuildRejectsChoice() async throws {
        service.runsFromTemporaryLocation = true
        helper.reportedBuild = "2"
        let controller = makeController()
        try await waitUntil { controller.serviceState == .needsApplicationsFolder }
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectManual()
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNotNil(controller.lastError)
        await settle()
        XCTAssertTrue(helper.writes.isEmpty)
    }

    /// 临时位置里选模式：不记成等服务就绪的期望，直接说明原因，也不下发。
    func testTemporaryLocationChoiceShowsReasonAndDoesNotWrite() async throws {
        service.status = .notRegistered
        service.runsFromTemporaryLocation = true
        let controller = makeController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectManual()
        XCTAssertEqual(controller.mode, .automatic)
        XCTAssertNotNil(controller.lastError)
        XCTAssertTrue(helper.writes.isEmpty)
    }

    // MARK: - DarkWake 里用户的操作

    /// 无显示器的 Mac 被远程唤醒停在 DarkWake，用户点预设要生效。
    func testUserPresetDuringDarkWakeIsApplied() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.dark))
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectPreset(.builtIn(.balanced))
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { controller.activeMode == .preset(.builtIn(.balanced)) }
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertNil(controller.lastError)
    }

    /// 只有 DarkWake、没人操作：不能下发，采样也不能把暂停解开。
    func testDarkWakeAloneNeverWrites() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        let writes = helper.writes.count
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.dark))
        for _ in 0..<3 {
            controller.update(with: snapshot(fans: [fan(0), fan(1)], celsius: 95))
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertEqual(helper.writes.count, writes)
        XCTAssertEqual(helper.restores, 0)
    }

    /// DarkWake 里改手动转速要下发，睡眠和 DarkWake 的时间不算进手动时长。
    func testManualAdjustmentDuringDarkWakeIsAppliedAndKeepsRemainingTime() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectManual()
        try await waitUntil { controller.activeMode == .manual && controller.handBackDeadline != nil }
        try await Task.sleep(for: .milliseconds(1200))
        let remainingBeforeSleep = try XCTUnwrap(controller.handBackDeadline).timeIntervalSinceNow
        let writes = helper.writes.count

        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.dark))
        try await Task.sleep(for: .milliseconds(1200))
        controller.setManualPercent(80)
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { helper.writes.count == writes + 1 && !controller.isApplying }
        XCTAssertEqual(helper.writes.last?[0], Float(Self.minimumRPM + (Self.maximumRPM - Self.minimumRPM) * 0.8))
        let remainingAfter = try XCTUnwrap(controller.handBackDeadline).timeIntervalSinceNow
        XCTAssertEqual(remainingAfter, remainingBeforeSleep, accuracy: 0.5)
    }

    /// DarkWake 里用户操作后又进入睡眠：再次暂停，下次完全唤醒照常重新下发。
    func testDarkWakeChoiceThenSleepPausesAgain() async throws {
        let controller = try await makeReadyController()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.dark))
        controller.selectManual()
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { controller.activeMode == .manual }
        controller.handlePowerEvent(.willSleep)
        let writes = helper.writes.count
        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)]))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(helper.writes.count, writes)
        controller.handlePowerEvent(.didWake(.full))
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil(timeout: 10) { helper.writes.count == writes + 1 }
    }

    // MARK: - 锁定重试放弃时的提示

    private static let restartAdvice = FanitoLocalization.string("The SMC still refuses fan writes. Restarting your Mac clears it.")

    /// 后台重试用的时钟：第一次等待挂住，等首次失败的交还做完再放行；之后的等待立刻返回并推进时钟。
    private final class LockoutClock {
        var now = 100.0
        var sleeps = 0
        var delays: [TimeInterval] = []
        let firstDelay = Gate()
    }

    private func makeLockoutController(_ clock: LockoutClock) async throws -> FanController {
        sampleClock = { clock.now }
        let controller = FanController(helper: helper, serviceManager: service, defaults: defaults, clock: { clock.now }, sleep: { delay in
            clock.sleeps += 1
            clock.delays.append(delay)
            if clock.sleeps == 1 { await clock.firstDelay.wait() } else { clock.now += delay }
        })
        try await waitUntil { controller.serviceState == .ready }
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.onFreshSampleNeeded = { [weak controller, weak self] in
            guard let self else { return }
            controller?.update(with: self.snapshot(fans: [self.fan(0), self.fan(1)]))
        }
        controller.automaticRestoreDuration = .never
        return controller
    }

    /// 睡眠中、服务没就绪、没温度时每次尝试都被跳过：用完窗口后不能叫用户重启。
    func testLockoutWindowEndsWithoutRestartAdviceWhenEveryAttemptWasSkipped() async throws {
        let clock = LockoutClock()
        defer { clock.firstDelay.open() }
        let controller = try await makeLockoutController(clock)
        helper.queueWrites(FakeFailure.lockout)
        controller.selectManual()
        try await waitUntil { clock.sleeps == 1 && !controller.isApplying }
        service.status = .requiresApproval
        clock.firstDelay.open()
        let reason = FanitoLocalization.string("The fan control service is waiting for your approval in System Settings > Login Items.")
        try await waitUntil { clock.sleeps > 5 && controller.lastError?.contains(reason) == true }
        XCTAssertNotEqual(controller.lastError, Self.restartAdvice)
        XCTAssertEqual(helper.writes.count, 1, "每次尝试都被跳过，不该再写")
    }

    /// 后台尝试被 SMC 真的拒绝过：窗口用完才建议重启。
    func testLockoutWindowEndsWithRestartAdviceAfterAttemptsWereRefused() async throws {
        let clock = LockoutClock()
        defer { clock.firstDelay.open() }
        let controller = try await makeLockoutController(clock)
        for _ in 0..<40 { helper.queueWrites(FakeFailure.lockout) }
        controller.selectManual()
        try await waitUntil { clock.sleeps == 1 && !controller.isApplying }
        clock.firstDelay.open()
        try await waitUntil(timeout: 10) { controller.lastError?.contains(Self.restartAdvice) == true }
        XCTAssertGreaterThan(helper.writes.count, 2)
    }

    /// 后台尝试遇到不是锁定的失败（写入没回应、别的 SMC 错误）：停止重试，直接给出该错误。
    func testNonLockoutFailureInBackgroundAttemptStopsRetrying() async throws {
        for failure in [FakeFailure.smc, FakeFailure.timeout] {
            helper = FakeHelper()
            let clock = LockoutClock()
            let controller = try await makeLockoutController(clock)
            helper.queueWrites(FakeFailure.lockout, failure)
            controller.selectManual()
            try await waitUntil { clock.sleeps == 1 && !controller.isApplying }
            clock.firstDelay.open()
            try await waitUntil { helper.writes.count >= 2 && !controller.isApplying }
            await settle()
            XCTAssertEqual(helper.writes.count, 2, "不是锁定的失败不该再排下一次")
            // 超时必须重新确认交还，但不能再重试写入。
            let timedOut = (failure as? HelperClientError)?.isTimeout == true
            XCTAssertEqual(clock.delays, timedOut ? [30, 5] : [30])
            XCTAssertEqual(helper.restores, 2)
            XCTAssertNotNil(controller.lastError)
            let expected = try XCTUnwrap((failure as? HelperClientError)?.userMessage)
            XCTAssertTrue(controller.lastError?.contains(expected) == true, "应直接给出该错误")
            XCTAssertNotEqual(controller.lastError, Self.restartAdvice)
            XCTAssertFalse(controller.lastError?.contains(FanitoLocalization.format("Fanito will retry automatically in about %d seconds.", 30)) == true)
        }
    }

    // MARK: - 关机时退出

    /// 关机通知之后交还失败：不弹「没能交还」提示，直接放行退出。
    func testPowerOffNoticeSuppressesFailureAlertAfterFailedHandBack() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        var alerts = 0
        controller.confirmQuitAfterHandBackFailure = { _ in alerts += 1; return false }
        controller.noteSystemPowerOff()
        helper.queueRestores(FakeFailure.handBackRefused)
        var shouldQuit: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: false) { shouldQuit = $0 }
        try await waitUntil { shouldQuit != nil }
        XCTAssertEqual(shouldQuit, true)
        XCTAssertEqual(alerts, 0)
    }

    /// 普通退出交还失败仍要问用户；选「取消」就不退出。
    func testPlainQuitStillAsksWhenHandBackFails() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        var alerts = 0
        controller.confirmQuitAfterHandBackFailure = { _ in alerts += 1; return false }
        helper.queueRestores(FakeFailure.handBackRefused)
        var shouldQuit: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: false) { shouldQuit = $0 }
        try await waitUntil { shouldQuit != nil }
        XCTAssertEqual(shouldQuit, false)
        XCTAssertEqual(alerts, 1)
    }

    /// 关机时服务迟迟不回：4 秒左右就放行退出，不弹窗。
    func testShutdownGivesUpWaitingForHandBackAfterShortTimeout() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        var alerts = 0
        controller.confirmQuitAfterHandBackFailure = { _ in alerts += 1; return false }
        let gate = Gate()
        helper.restoreGate = gate
        var shouldQuit: Bool?
        let start = Date()
        controller.handBackBeforeQuit(isSystemShutdown: true) { shouldQuit = $0 }
        try await waitUntil(timeout: FanController.shutdownHandBackTimeout + 3) { shouldQuit != nil }
        XCTAssertEqual(shouldQuit, true)
        XCTAssertEqual(Date().timeIntervalSince(start), FanController.shutdownHandBackTimeout, accuracy: 1.5)
        XCTAssertEqual(alerts, 0)
        gate.open()
    }

    /// 平时退出：同样的迟迟不回，过了关机的超时仍在等，不会提前放行或弹窗。
    func testPlainQuitWaitsLongerThanShutdownTimeout() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        var alerts = 0
        controller.confirmQuitAfterHandBackFailure = { _ in alerts += 1; return false }
        let gate = Gate()
        helper.restoreGate = gate
        var shouldQuit: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: false) { shouldQuit = $0 }
        try await Task.sleep(for: .seconds(FanController.shutdownHandBackTimeout + 1))
        XCTAssertNil(shouldQuit)
        XCTAssertEqual(alerts, 0)
        gate.open()
        try await waitUntil { shouldQuit != nil }
        XCTAssertEqual(shouldQuit, true)
    }

    func testUnattendedUpdateRequiresConfirmedReleaseEvenAtShutdown() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        controller.confirmQuitAfterHandBackFailure = { _ in XCTFail("无人更新不弹窗"); return true }
        helper.queueRestores(FakeFailure.handBackRefused)
        var allowed: Bool?
        controller.handBackBeforeQuit(isSystemShutdown: true, requiresConfirmation: true) { allowed = $0 }
        try await waitUntil { allowed != nil }
        XCTAssertEqual(allowed, false)
        XCTAssertEqual(controller.phase, .recoveryRequired)
        XCTAssertNotNil(controller.lastError)
    }

    func testManualRenewalWhileUnlockingUsesNewFrameOnly() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        let gate = Gate()
        defer { gate.open() }
        helper.writeGate = gate
        try await waitUntil { controller.serviceState == .ready }
        var requests = 0
        controller.onFreshSampleNeeded = { requests += 1 }
        let initial = snapshot(fans: [fan(0), fan(1)])
        controller.update(with: initial)
        controller.automaticRestoreDuration = .never
        controller.selectManual()
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(helper.writes.isEmpty)
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { helper.writes.count == 1 }
        XCTAssertEqual(controller.phase, .applying)
        XCTAssertTrue(controller.confirmedTargets.isEmpty)
        XCTAssertTrue(controller.hasControlActivity)
        now += 2
        controller.update(with: initial)
        XCTAssertTrue(helper.renewals.isEmpty)
        let fresh = snapshot(fans: [fan(0), fan(1)])
        controller.update(with: fresh)
        try await waitUntil { helper.renewals.count == 1 }
        XCTAssertEqual(helper.renewals.first, fresh.thermalFrame?.stamp)
        gate.open()
        try await waitUntil { controller.phase == .controlled }
        XCTAssertEqual(controller.confirmedTargets, [0: 3100, 1: 3100])
        XCTAssertNil(controller.manualRemaining)
        controller.selectAutomatic()
        try await waitUntil { controller.phase == .released }
        XCTAssertFalse(controller.hasControlActivity)
    }

    func testCachedSafetyReadingCannotRenewManualWithoutPressure() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let fans = [fan(0, manual: true), fan(1, manual: true)]
        var value = snapshot(fans: fans)
        controller.update(with: value)
        controller.selectManual()
        try await waitUntil { controller.phase == .controlled }
        now += 2
        let cached = value.thermalFrame?.cpu
        value = snapshot(fans: fans)
        value.thermalFrame?.cpu = cached
        value.thermalFrame?.gpu = nil
        value.thermalFrame?.pressure = nil
        controller.update(with: value)
        await settle()
        XCTAssertTrue(helper.renewals.isEmpty)
        now += 2
        controller.update(with: snapshot(fans: fans))
        try await waitUntil { helper.renewals.count == 1 }
    }

    func testManualLeaseExpiresOnUnobservedFramesAndLateSampleCannotReviveIt() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let fans = [fan(0, manual: nil), fan(1, manual: nil)]
        controller.automaticRestoreDuration = .never
        controller.update(with: snapshot(fans: fans))
        controller.selectManual()
        try await waitUntil { controller.phase == .controlled }
        for offset in stride(from: 2, through: 10, by: 2) {
            now = 100 + Double(offset)
            var missing = snapshot(fans: fans, forceTest: nil)
            missing.thermalFrame?.cpu = nil
            missing.thermalFrame?.gpu = nil
            missing.thermalFrame?.pressure = nil
            controller.update(with: missing)
        }
        now += 1
        XCTAssertNotEqual(controller.phase, .controlled)
        controller.update(with: snapshot(fans: fans))
        await settle()
        XCTAssertTrue(helper.renewals.isEmpty)
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertEqual(helper.restores, 1)
        XCTAssertEqual(controller.mode, .automatic)
    }

    func testLeaseDeadlineOnlyMovesWithTimelyAcknowledgement() {
        var state = ControlStateMachine()
        let first = SampleStamp(epoch: 0, sampleID: 1, capturedAt: 100)
        state.acknowledgeLease(first, sentAt: 100, now: 101)
        state.acknowledgeLease(first, sentAt: 105, now: 105)
        XCTAssertFalse(state.leaseExpired(at: 109))
        XCTAssertTrue(state.leaseExpired(at: 110))
        state.acknowledgeLease(.init(epoch: 0, sampleID: 2, capturedAt: 109), sentAt: 109, now: 111)
        XCTAssertTrue(state.leaseExpired(at: 111))
    }

    func testRecoveryDropsLeaseDeadlineInsteadOfReschedulingExpiredTimer() {
        var state = ControlStateMachine()
        state.acknowledgeLease(.init(epoch: 0, sampleID: 1, capturedAt: 100), sentAt: 100, now: 101)
        XCTAssertEqual(state.leaseDeadline, 110)
        state.transition(to: .recoveryRequired)
        XCTAssertNil(state.leaseDeadline)
    }

    func testWakeChecksExistingSessionBeforeTakingControlAgain() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .builtIn(.strong))
        let gate = Gate()
        defer { gate.open() }
        helper.statusGate = gate
        controller.handlePowerEvent(.willSleep)
        controller.handlePowerEvent(.didWake(.full))
        now += 3
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        await settle()
        XCTAssertEqual(helper.statusCalls, 1)
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertNotEqual(controller.phase, .controlled)
        gate.open()
        try await waitUntil { helper.writes.count == 2 && controller.isControlling }
    }

    func testNoDataAfterChangingSourceDoesNotHoldOldTargetIndefinitely() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .fallback)
        var curve = try XCTUnwrap(controller.curve(for: .fallback))
        curve.sensor = .ssd
        controller.updateCurve(curve, for: .fallback)
        now += 31
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        XCTAssertEqual(controller.mode, .automatic)
        try await waitUntil { controller.phase == .released }
    }

    func testFaultDuringIndefiniteManualRequiresExplicitReselection() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let fans = [fan(0, manual: true), fan(1, manual: true)]
        controller.update(with: snapshot(fans: fans))
        controller.automaticRestoreDuration = .never
        var alarms = 0
        controller.onFanFault = { alarms += 1 }
        controller.selectManual()
        try await waitUntil { controller.phase == .controlled }
        helper.queueRenewals(HelperClientError(receipt: ControlReceipt(
            requestID: UUID(), rejection: .protectionTriggered, fault: "fan0.stalled"
        )))
        now += 2
        controller.update(with: snapshot(fans: fans))
        try await waitUntil { controller.mode == .automatic }
        now += 60
        controller.update(with: snapshot(fans: fans))
        await settle()
        XCTAssertEqual(alarms, 1)
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertEqual(defaults.string(forKey: FanPreferenceKey.lastMode), "automatic")
        controller.selectManual()
        try await waitUntil { controller.phase == .controlled }
        XCTAssertEqual(helper.explicitRequests, [true, true])
    }

    func testAcquisitionWaitsForFreshFrameAndNeverExtendsDeadlineFromDuplicate() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let fans = [fan(0), fan(1)]
        controller.update(with: snapshot(fans: fans))
        now += 16
        controller.selectPreset(.builtIn(.balanced))
        await settle()
        XCTAssertTrue(helper.writes.isEmpty)
        let sample = snapshot(fans: fans)
        now += 3
        controller.update(with: sample)
        try await waitUntil { controller.phase == .controlled }
        // 持续获得新鲜热压力，但同一批芯片温度不能更新来源截止时间。
        for step in 1...5 {
            now += 5
            var cached = snapshot(fans: [fan(0, manual: true), fan(1, manual: true)])
            cached.thermalFrame?.cpu = sample.thermalFrame?.cpu
            cached.thermalFrame?.gpu = sample.thermalFrame?.gpu
            controller.update(with: cached)
            try await waitUntil { helper.renewals.count == step }
        }
        now += 1
        controller.update(with: sample)
        XCTAssertEqual(controller.phase, .controlled)
        now += 1
        controller.update(with: sample)
        XCTAssertEqual(controller.mode, .automatic)
    }

    func testManualWakeRequiresPostWakeObservationAndMonotonicCountdown() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        let before = snapshot(fans: [fan(0), fan(1)])
        controller.update(with: before)
        controller.selectManual()
        try await waitUntil { controller.phase == .controlled }
        now += 300
        XCTAssertEqual(controller.manualRemaining, 3300)
        controller.handlePowerEvent(.willSleep)
        now += 60
        controller.handlePowerEvent(.didWake(.full))
        now += 2
        controller.update(with: before)
        XCTAssertNotEqual(controller.phase, .controlled)
        XCTAssertEqual(helper.writes.count, 1)
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        try await waitUntil { helper.writes.count == 2 && controller.phase == .controlled }
        XCTAssertEqual(controller.manualRemaining, 3300)
        XCTAssertEqual(helper.explicitRequests, [true, false])
    }

    func testUnknownModesAndFrequentTargetChangesCannotHideDrift() {
        var state = ControlStateMachine()
        state.confirm([0: 1800], requested: [0: 1800], at: 100)
        for attempt in 1...4 {
            let now = 100.0 + Double(attempt) * 6
            state.confirm([0: 1800 + attempt], requested: [0: 1800 + attempt], at: now - 1)
            XCTAssertEqual(state.drift(modes: [nil], at: now), .none)
            XCTAssertEqual(state.drift(modes: [false], at: now), attempt == 4 ? .abandon : .repair)
        }
    }

    func testQuantizedHardwareTargetDoesNotCauseEndlessRewrites() {
        var state = ControlStateMachine()
        // fpe2 预量化与读回转整数的方向可能相反。
        state.confirm([0: 2001], requested: [0: 2000], at: 100)
        XCTAssertEqual(state.confirmedTargets, [0: 2001])
        XCTAssertEqual(state.lastRequest, [0: 2000])
        state.transition(to: .releasing)
        XCTAssertTrue(state.confirmedTargets.isEmpty)
        XCTAssertTrue(state.lastRequest.isEmpty)
    }

    func testControlStateSerializesRequestsAndKeepsRecoveryBackoff() {
        var state = ControlStateMachine()
        state.beginRequest(.hard)
        let first = state.token
        state.beginWrite(SampleStamp(epoch: 0, sampleID: 1, capturedAt: 100))
        XCTAssertFalse(state.canStartOperation(releasing: false))
        XCTAssertTrue(state.canStartOperation(releasing: true))
        state.beginRequest(.hard)
        XCTAssertNotEqual(first, state.token)
        state.beginRelease()
        XCTAssertFalse(state.canStartOperation(releasing: true))
        state.endWrite()
        for attempt in 1...7 {
            let now = TimeInterval(100 + attempt * 5)
            state.releaseFailed(at: now)
            XCTAssertEqual(state.nextAttempt, now + (attempt < 5 ? 5 : 60))
            XCTAssertEqual(state.phase, .recoveryRequired)
            XCTAssertFalse(state.canStartOperation(releasing: false))
            XCTAssertTrue(state.canStartOperation(releasing: true))
            state.beginRelease()
        }
        state.released(resuming: false)
        XCTAssertEqual(state.phase, .released)
        XCTAssertTrue(state.canStartOperation(releasing: false))
    }

    func testDuplicateStampDoesNotExtendSensorDeadlineEvenWithChangedTimestamp() {
        var state = ControlStateMachine()
        state.observeTemperature(SampleStamp(epoch: 1, sampleID: 4, capturedAt: 100))
        state.observeTemperature(SampleStamp(epoch: 1, sampleID: 4, capturedAt: 125))
        state.observeTemperature(SampleStamp(epoch: 0, sampleID: 100, capturedAt: 126))
        XCTAssertEqual(state.temperatureDeadline, 130)
    }

    func testSelectionAndSourceChangeRetireOldConfirmationUntilFreshSample() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        try await engage(controller, .builtIn(.strong))
        let fans = [fan(0, manual: true), fan(1, manual: true)]
        let old = snapshot(fans: fans)
        var requests = 0
        controller.onFreshSampleNeeded = { requests += 1 }
        now += 1
        controller.selectPreset(.builtIn(.quiet))
        XCTAssertEqual(requests, 1)
        XCTAssertNotEqual(controller.phase, .controlled)
        XCTAssertTrue(controller.confirmedTargets.isEmpty)
        controller.update(with: old)
        await settle()
        XCTAssertEqual(helper.writes.count, 1)
        controller.update(with: snapshot(fans: fans))
        try await waitUntil { controller.activeMode == .preset(.builtIn(.quiet)) }
        var curve = try XCTUnwrap(controller.curve(for: .builtIn(.quiet)))
        curve.sensor = .gpu
        controller.updateCurve(curve, for: .builtIn(.quiet))
        XCTAssertEqual(requests, 2)
        XCTAssertNotEqual(controller.phase, .controlled)
        XCTAssertTrue(controller.confirmedTargets.isEmpty)
        controller.update(with: snapshot(fans: fans))
        try await waitUntil { helper.writes.count == 3 && controller.isControlling }
    }

    func testLeaseCannotBeReissuedByLateConnectionOrByChangingTargets() async throws {
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.balanced))
        let gate = Gate()
        defer { gate.open() }
        helper.buildGate = gate
        helper.disconnect()
        controller.selectManual()
        await settle()
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertNotEqual(controller.phase, .controlled)
        XCTAssertEqual(controller.serviceState, .checking)
    }

    func testMissingSafetySampleCannotStartManualAndUnknownForceTestCannotConfirmRelease() async throws {
        let controller = try await makeReadyController()
        let fans = [fan(0), fan(1)]
        var unknown = snapshot(fans: fans, forceTest: nil)
        unknown.thermalFrame = nil
        controller.update(with: unknown)
        controller.selectManual()
        await settle()
        XCTAssertTrue(helper.writes.isEmpty)
        controller.update(with: snapshot(fans: fans, forceTest: nil))
        try await waitUntil { controller.phase == .controlled }
        service.status = .notRegistered
        controller.selectAutomatic()
        XCTAssertEqual(controller.phase, .recoveryRequired)
        var absent = snapshot(fans: fans, forceTest: nil)
        absent.power.forceTestCapability = .absent
        controller.update(with: absent)
        XCTAssertEqual(controller.phase, .released)
    }

    func testManualCanSelectSSDThenWaitsForFreshDriveSample() async throws {
        defer { FanThermalDemand.set(.init()) }
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        var curve = try XCTUnwrap(controller.curve(for: .fallback))
        curve.sensor = .ssd
        controller.updateCurve(curve, for: .fallback)
        let fans = [fan(0, manual: true), fan(1, manual: true)]
        var initial = snapshot(fans: fans)
        let cached = TemperatureReading.single(source: "NVMe SMART (internal)", name: "SSD", value: 42,
                                               stamp: try XCTUnwrap(initial.thermalFrame?.stamp), deviceID: 1)
        initial.thermalFrame?.ssd = cached
        controller.update(with: initial)
        var requests = 0
        controller.onFreshSampleNeeded = { requests += 1 }
        now += 1
        controller.selectManual()
        var manual = snapshot(fans: fans)
        manual.thermalFrame?.ssd = cached
        controller.update(with: manual)
        try await waitUntil { controller.activeMode == .manual }
        now += 1
        controller.selectPreset(.fallback)
        XCTAssertEqual(controller.mode, .preset(.fallback))
        XCTAssertEqual(requests, 2)
        var next = snapshot(fans: fans)
        next.thermalFrame?.ssd = cached
        controller.update(with: next)
        await settle()
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertFalse(controller.isControlling)
        var fresh = snapshot(fans: fans)
        let stamp = try XCTUnwrap(fresh.thermalFrame?.stamp)
        fresh.thermalFrame?.ssd = .single(source: "NVMe SMART (internal)", name: "SSD", value: 65,
                                          stamp: stamp, deviceID: 1)
        controller.update(with: fresh)
        try await waitUntil { controller.activeMode == .preset(.fallback) }
        XCTAssertEqual(controller.controlTemperature, 65)
        XCTAssertEqual(helper.writes.count, 2)
    }

    func testChangedInternalDriveRequiresExplicitConsent() async throws {
        var now = 100.0
        let controller = makeController(clock: { now })
        try await waitUntil { controller.serviceState == .ready }
        func disk(_ id: UInt64) -> SystemSnapshot {
            var value = snapshot(fans: [fan(0, manual: true), fan(1, manual: true)])
            if let stamp = value.thermalFrame?.stamp {
                value.thermalFrame?.ssd = .single(source: "NVMe SMART (internal)", name: "SSD", value: 50, stamp: stamp, deviceID: id)
            }
            return value
        }
        var curve = try XCTUnwrap(controller.curve(for: .fallback))
        curve.sensor = .ssd
        controller.updateCurve(curve, for: .fallback)
        controller.update(with: disk(1))
        controller.selectPreset(.fallback)
        try await waitUntil { controller.phase == .controlled }
        now += 2
        controller.update(with: disk(2))
        try await waitUntil { controller.phase == .released }
        XCTAssertEqual(helper.writes.count, 1)
        XCTAssertEqual(controller.mode, .automatic)
        controller.selectPreset(.fallback)
        try await waitUntil { controller.phase == .controlled }
        XCTAssertEqual(helper.explicitRequests, [true, true])
    }

    func testPresetRetargetKeepsConfirmedStateUntilReceipt() async throws {
        // 曲线按温度换目标时，回执回来前风扇仍按已确认的转速在转；曾每次都闪一下「尚未生效 / 正在应用」，风扇卡片的目标也跟着消失
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        try await waitUntil { controller.phase == .controlled && !controller.confirmedTargets.isEmpty }
        let confirmed = controller.confirmedTargets
        let gate = Gate()
        defer { gate.open() }
        helper.writeGate = gate
        let writes = helper.writes.count
        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], celsius: 90, forceTest: true))
        try await waitUntil { helper.writes.count == writes + 1 }
        XCTAssertEqual(controller.phase, .controlled)
        XCTAssertEqual(controller.confirmedTargets, confirmed)
        gate.open()
        try await waitUntil { !controller.confirmedTargets.isEmpty && controller.confirmedTargets != confirmed }
        XCTAssertEqual(controller.phase, .controlled)
    }

    func testPresetInfoLineKeepsItsHeightWhileReadingsChange() async throws {
        // 英文、俄文这一行曾在「按某温度调节 + 已确认转速」时折成两行，下发新转速的那一下变成「正在应用」只剩一行，面板跟着一抽一放
        let saved = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer {
            UserDefaults.standard.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
        }
        let controller = try await makeReadyController()
        try await engage(controller, .builtIn(.strong))
        let section = FanControlSection(fanController: controller)
        defer { section.refresh(active: false) }
        var heights: [AppLanguage: [String: CGFloat]] = [:]
        func record(_ state: String) {
            for language in AppLanguage.allCases {
                UserDefaults.standard.setVolatileDomain(saved.merging(["appLanguage": language.rawValue]) { $1 },
                                                        forName: UserDefaults.argumentDomain)
                NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
                section.refresh(active: true)
                heights[language, default: [:]][state] = section.frame.height
            }
        }
        for celsius in stride(from: 45.0, through: 95, by: 5) {
            controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], celsius: celsius, forceTest: true))
            record("\(celsius) sent")
            try await waitUntil { controller.phase == .controlled && controller.controlTemperature == celsius }
            record("\(celsius) \(controller.phase)")
        }
        // 换预设到硬件确认前是「尚未生效 / 正在应用」
        controller.selectPreset(.builtIn(.quiet))
        record("switch \(controller.phase)")
        try await waitUntil { controller.phase == .controlled }
        XCTAssertTrue(heights[.english]?.keys.contains { $0.hasSuffix("applying") } == true, "要覆盖到正在应用的那一下")
        XCTAssertEqual(heights.count, AppLanguage.allCases.count)
        for (language, values) in heights {
            XCTAssertEqual(Set(values.values).count, 1, "\(language): \(values.sorted { $0.key < $1.key })")
        }
    }

    // MARK: - 工具

    private static let minimumRPM = 1200.0
    nonisolated private static let maximumRPM = 5000.0

    private var sampleClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var nextSampleID: UInt64 = 0

    private func makeController(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> FanController {
        sampleClock = clock
        return FanController(helper: helper, serviceManager: service, defaults: defaults, clock: clock)
    }

    private func makeReadyController() async throws -> FanController {
        let controller = makeController()
        try await waitUntil { controller.serviceState == .ready }
        return controller
    }

    /// 选一个预设并等它生效；之后的采样读到风扇在手动。
    private func engage(_ controller: FanController, _ id: CoolingPresetID) async throws {
        controller.update(with: snapshot(fans: [fan(0), fan(1)]))
        controller.selectPreset(id)
        try await waitUntil { controller.activeMode == .preset(id) }
        controller.update(with: snapshot(fans: [fan(0, manual: true), fan(1, manual: true)], forceTest: true))
    }

    private func fan(_ index: Int, manual: Bool? = false, maximum: Double? = maximumRPM) -> FanUsage {
        FanUsage(
            index: index, name: "Fan \(index + 1)", revolutionsPerMinute: 2000,
            minimumRPM: Self.minimumRPM, maximumRPM: maximum, targetRPM: 2000, isManual: manual
        )
    }

    private func snapshot(fans: [FanUsage], celsius: Double = 50, forceTest: Bool? = false) -> SystemSnapshot {
        var snapshot = SystemSnapshot()
        snapshot.sampledAt = sampleClock()
        nextSampleID += 1
        let stamp = SampleStamp(epoch: 0, sampleID: nextSampleID, capturedAt: snapshot.sampledAt)
        let reading = TemperatureReading(source: "SMC", sensors: [TemperatureSensor(name: "Tc00", valueCelsius: celsius)], stamp: stamp)
        snapshot.thermalFrame = ThermalFrame(stamp: stamp, cpu: reading, gpu: reading, pressure: .nominal)
        snapshot.power.forceTestCapability = forceTest == nil ? .unknown : .present
        snapshot.power.cpuTemperatureCelsius = celsius
        snapshot.power.gpuTemperatureCelsius = celsius
        snapshot.power.fans = fans
        snapshot.power.reportedFanCount = 2
        snapshot.power.fanForceTestSet = forceTest
        return snapshot
    }

    private struct WaitTimedOut: Error {}

    /// 等条件满足；超时记一条失败并结束当前测试，后面的断言不再跑（免得越界崩掉整个测试进程）。
    private func waitUntil(
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("条件在 \(timeout) 秒内没有满足", file: file, line: line)
                throw WaitTimedOut()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 等在途的回调跑完，用来确认某件事没有发生。
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(300))
    }
}
