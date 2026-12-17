import AppKit
import XCTest
@testable import Fanito

private actor CurveSampler: SnapshotSampler {
    func setPanelVisible(_ isVisible: Bool) {}
    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool
    ) async -> SystemSnapshot { await SystemSnapshot() }
}

@MainActor
final class CurveEditorTests: XCTestCase {
    private let suite = "com.seaony.FanitoTests.curveEditor"
    private var window: NSWindow!
    private var page: FanSettings!
    private var service: FakeServiceManager!

    override func setUp() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        service = FakeServiceManager()
        service.status = .notRegistered
        let controller = FanController(helper: FakeHelper(), serviceManager: service, defaults: defaults)
        let monitor = SystemMonitor(
            sampler: CurveSampler(), defaults: defaults, historyURL: nil,
            alertMonitor: AlertMonitor(defaults: defaults) { _ in XCTFail("不应发送通知") }
        )
        page = FanSettings(monitor: monitor, fanController: controller,
                           updates: UpdateController(bundle: Bundle(for: CurveEditorTests.self)))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 800),
                          styleMask: .titled, backing: .buffered, defer: false)
        window.contentView?.addSubview(page)
        page.refresh()
        XCTAssertFalse(window.isVisible)
    }

    override func tearDown() async throws {
        window.makeFirstResponder(nil)
        page.monitor.stop()
        page = nil
        window = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        FanThermalDemand.set(.init())
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in
            if let match = child as? T { return [match] }
            return descendants(type, in: child)
        }
    }

    /// 画布的子视图里除了控制点还有气泡层，按读屏角色挑出控制点，从左到右排
    private func handles(in canvas: FanCurveCanvas) -> [NSView] {
        canvas.subviews.filter { $0.accessibilityRole() == .button }.sorted { $0.frame.midX < $1.frame.midX }
    }

    func testPendingManualTargetIsMarkedOnScreen() throws {
        service.status = .requiresApproval
        let controller = page.fanController
        controller.refreshServiceStatus()
        var snapshot = SystemSnapshot()
        snapshot.power.fans = [FanUsage(index: 0, name: "Fan", revolutionsPerMinute: 2000,
                                        minimumRPM: 1000, maximumRPM: 5000, targetRPM: 2000, isManual: false)]
        snapshot.power.reportedFanCount = 1
        controller.update(with: snapshot)
        controller.selectManual()
        let section = FanControlSection(fanController: controller)
        section.refresh(active: true)
        defer { section.refresh(active: false) }
        let pending = FanitoLocalization.string("Target, not applied yet")
        XCTAssertTrue(descendants(NSTextField.self, in: section).contains { !$0.isHidden && $0.stringValue == pending })
        XCTAssertEqual(controller.activeMode, .automatic)
    }

    func testCurveEditorOffersAggregationAndRejectsInvalidRPMRange() throws {
        let picker = try XCTUnwrap(descendants(FanitoMenuPicker.self, in: page).first {
            $0.title == FanitoLocalization.string("Hottest")
        })
        XCTAssertFalse(picker.isHiddenOrHasHiddenAncestor)
        let invalid = FanUsage(index: 0, name: "Fan", revolutionsPerMinute: 1000, minimumRPM: 2000, maximumRPM: 1000)
        XCTAssertNil(FanCurveEditing.rpmText(forPercent: 55, fans: [invalid]))
    }

    func testManualCountdownAndPersistentRecoveryLeaveNoDismissAction() throws {
        XCTAssertEqual(FanControlSection.countdown(3599.2), "1:00:00")
        XCTAssertEqual(FanControlSection.countdown(58.5), "0:59")
        XCTAssertEqual(FanControlSection.countdown(-1), "0:00")
        let error = FanErrorCard(message: "Stopped", persistent: true) { XCTFail("恢复中不能关闭") }
        XCTAssertTrue(descendants(PanelButton.self, in: error).isEmpty)
    }

    func testFahrenheitEditorUsesWholeCelsiusStepsAndKeepsNeighbourSpacing() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let editor = FanCurveSection(
            controller: controller, presetID: .fallback, selected: original.points.first?.id, sources: [(.maxChip, "CPU / GPU")],
            alertCelsius: 80, unit: .fahrenheit, menu: nil
        )
        editor.refresh()
        let input = try XCTUnwrap(descendants(NSTextField.self, in: editor.section).first {
            $0.isEditable && $0.accessibilityLabel()?.contains("°F") == true
        })
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: editor.section).first)
        let handle = try XCTUnwrap(handles(in: canvas).first)
        XCTAssertEqual(input.stringValue, "104")
        XCTAssertEqual(handle.toolTip, "104°F, 0%")
        XCTAssertEqual(controller.curve(for: .fallback), original)

        func enter(_ text: String) {
            input.stringValue = text
            input.delegate?.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: input))
        }
        enter("105")
        XCTAssertEqual(controller.curve(for: .fallback)?.points.first?.celsius, 41)
        XCTAssertEqual(input.stringValue, "106")
        let stepper = try XCTUnwrap(input.superview?.subviews.compactMap { $0 as? FanitoStepper }.first)
        XCTAssertTrue(stepper.accessibilityPerformIncrement())
        XCTAssertEqual(controller.curve(for: .fallback)?.points.first?.celsius, 42)
        XCTAssertEqual(input.stringValue, "108")
        enter(String(Int.max))
        XCTAssertEqual(controller.curve(for: .fallback)?.points.first?.celsius, original.points[1].celsius - 1)
        XCTAssertEqual(input.stringValue, String(TemperatureUnit.fahrenheit.rounded(original.points[1].celsius - 1)))
        XCTAssertEqual(controller.curve(for: .fallback)?.points.dropFirst(), original.points.dropFirst())
    }

    func testSensorRefreshDoesNotSubmitPartialSpeedBeforePresetSwitch() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        XCTAssertTrue(try XCTUnwrap(handles(in: canvas).first).accessibilityPerformPress())
        let speed = try XCTUnwrap(descendants(NSTextField.self, in: page).first {
            $0.isEditable && $0.accessibilityLabel() == FanitoLocalization.string("Speed")
        })
        XCTAssertTrue(window.makeFirstResponder(speed))
        let editor = try XCTUnwrap(speed.currentEditor() as? NSTextView)
        editor.insertText("8", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 42
        controller.update(with: sample)
        page.refresh()
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "8")
        XCTAssertEqual(controller.curve(for: .fallback), original)

        editor.insertText("0", replacementRange: NSRange(location: 1, length: 0))
        page.editPreset(nil)
        XCTAssertEqual(controller.curve(for: .fallback)?.points.first?.percent, 80)
        XCTAssertEqual(controller.customPresets.first?.curve, original)
    }

    func testServiceRefreshDoesNotInterruptPointDrag() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        let handle = try XCTUnwrap(handles(in: canvas).first)
        let origin = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, offset: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: origin.x, y: origin.y + offset),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        handle.mouseDown(with: try event(.leftMouseDown, offset: 0))
        handle.mouseDragged(with: try event(.leftMouseDragged, offset: 114))
        service.status = .requiresApproval
        controller.refreshServiceStatus()
        page.refresh()
        XCTAssertTrue(canvas.window === window)
        XCTAssertEqual(controller.curve(for: .fallback), original)
        handle.mouseUp(with: try event(.leftMouseUp, offset: 114))
        XCTAssertEqual(controller.curve(for: .fallback)?.points.first?.percent, 50)
    }

    private func mouse(_ type: NSEvent.EventType, at location: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: location, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
    }

    private func speedField() throws -> NSTextField {
        try XCTUnwrap(descendants(NSTextField.self, in: page).first {
            $0.isEditable && $0.accessibilityLabel() == FanitoLocalization.string("Speed")
        })
    }

    func testFloatingEditorFollowsSelectionAndRemovesTheSelectedPoint() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        let speed = try speedField()
        // 打开时不选中任何点，编辑框不出来
        XCTAssertTrue(speed.isHiddenOrHasHiddenAncestor)

        let dots = handles(in: canvas)
        XCTAssertTrue(dots[1].accessibilityPerformPress())
        XCTAssertFalse(speed.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(speed.stringValue, String(Int(original.points[1].percent)))

        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        canvas.keyDown(with: escape)
        XCTAssertTrue(speed.isHiddenOrHasHiddenAncestor)

        XCTAssertTrue(dots[1].accessibilityPerformPress())
        let remove = try XCTUnwrap(descendants(FanitoFlatButton.self, in: page).first {
            $0.toolTip == FanitoLocalization.string("Remove this control point")
        })
        remove.performClick(nil)
        XCTAssertEqual(controller.curve(for: .fallback)?.points.map(\.id), original.points.map(\.id).filter { $0 != original.points[1].id })
        XCTAssertTrue(speed.isHiddenOrHasHiddenAncestor)
    }

    func testClickingNearTheCurveAddsAPointThatKeepsDragging() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        let dots = handles(in: canvas)
        // 用出厂曲线的两个点反推图上的坐标
        let (low, high) = (dots[0].frame, dots[3].frame)
        func location(_ celsius: Double, _ percent: Double) -> NSPoint {
            let a = original.points[0], b = original.points[3]
            let x = low.midX + (celsius - a.celsius) * (high.midX - low.midX) / (b.celsius - a.celsius)
            let y = low.midY + (percent - a.percent) * (high.midY - low.midY) / (b.percent - a.percent)
            return canvas.convert(NSPoint(x: x, y: y), to: nil)
        }
        let onCurve = location(66, original.percent(at: 66))
        canvas.mouseMoved(with: try mouse(.mouseMoved, at: onCurve))
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: onCurve))
        // 按住拖的时候只在图上预览，曲线不变，运行中的风扇也就不会收到中间值；编辑框先藏起来
        XCTAssertEqual(controller.curve(for: .fallback), original)
        XCTAssertTrue(try speedField().isHiddenOrHasHiddenAncestor)

        let target = original.percent(at: 66).rounded() + 10
        let raised = location(66, target)
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: raised))
        XCTAssertEqual(controller.curve(for: .fallback), original)
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: raised))
        let added = try XCTUnwrap(controller.curve(for: .fallback)?.points.first { $0.celsius == 66 })
        XCTAssertEqual(added.percent, target, accuracy: 1)
        XCTAssertEqual(controller.curve(for: .fallback)?.points.count, original.points.count + 1)
        XCTAssertFalse(try speedField().isHiddenOrHasHiddenAncestor)

        // 离曲线远的地方点一下只收起编辑框，不加点
        let away = location(50, 90)
        canvas.mouseMoved(with: try mouse(.mouseMoved, at: away))
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: away))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: away))
        XCTAssertEqual(controller.curve(for: .fallback)?.points.count, original.points.count + 1)
        XCTAssertTrue(try speedField().isHiddenOrHasHiddenAncestor)
    }

    func testDraggingAnotherPointFirstCommitsTheTypedValue() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        let dots = handles(in: canvas)
        XCTAssertTrue(dots[1].accessibilityPerformPress())
        let speed = try speedField()
        XCTAssertTrue(window.makeFirstResponder(speed))
        let editor = try XCTUnwrap(speed.currentEditor() as? NSTextView)
        editor.insertText("30", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))

        // 没按回车就直接去拖另一个点：输入先提交，拖动也照常生效
        let start = dots[2].convert(NSPoint(x: dots[2].bounds.midX, y: dots[2].bounds.midY), to: nil)
        let raised = NSPoint(x: start.x, y: start.y + 23)
        dots[2].mouseDown(with: try mouse(.leftMouseDown, at: start))
        dots[2].mouseDragged(with: try mouse(.leftMouseDragged, at: raised))
        dots[2].mouseUp(with: try mouse(.leftMouseUp, at: raised))
        let points = try XCTUnwrap(controller.curve(for: .fallback)?.points)
        XCTAssertEqual(points[1].percent, 30)
        XCTAssertEqual(points[2].percent, original.points[2].percent + 10, accuracy: 1)
    }

    func testRepeatedStepperClicksKeepSteppingTheSameWay() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        XCTAssertTrue(handles(in: canvas)[2].accessibilityPerformPress())
        let stepper = try XCTUnwrap(descendants(FanitoStepper.self, in: page).first {
            $0.accessibilityLabel() == FanitoLocalization.string("Speed")
        })
        // 鼠标移进浮框后停在转速步进器上半圆的同一个位置连点四下
        let box = try XCTUnwrap(stepper.superview?.superview)
        box.mouseEntered(with: try mouse(.mouseMoved, at: .zero))
        let location = stepper.convert(NSPoint(x: stepper.bounds.midX, y: 5), to: nil)
        let content = try XCTUnwrap(window.contentView)
        for _ in 0..<4 {
            let target = try XCTUnwrap(content.hitTest(content.convert(location, from: nil)) as? FanitoStepper)
            window.postEvent(try mouse(.leftMouseUp, at: location), atStart: false)
            target.mouseDown(with: try mouse(.leftMouseDown, at: location))
        }
        XCTAssertEqual(controller.curve(for: .fallback)?.points[2].percent, original.points[2].percent + 4)
    }

    func testEscapeInAFieldClosesTheEditorWithoutSaving() throws {
        let controller = page.fanController
        let original = try XCTUnwrap(controller.curve(for: .fallback))
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        XCTAssertTrue(handles(in: canvas)[1].accessibilityPerformPress())
        let speed = try speedField()
        XCTAssertTrue(window.makeFirstResponder(speed))
        let editor = try XCTUnwrap(speed.currentEditor() as? NSTextView)
        editor.insertText("80", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        // 和真按 Esc 一样，走字段编辑器的取消命令
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(speed.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(controller.curve(for: .fallback), original)
    }

    /// 这一步因为转速范围读不全没写进硬件：「现在」显示硬件确认过的转速，不把没下发的目标当成实际值。
    func testLiveReadingShowsConfirmedOutputWhenAWriteIsSkipped() async throws {
        var now = ProcessInfo.processInfo.systemUptime
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let controller = FanController(helper: FakeHelper(), serviceManager: FakeServiceManager(), defaults: defaults, clock: { now })
        var sampleID: UInt64 = 0
        func sample(_ celsius: Double, manual: Bool, missingRange: Bool = false) -> SystemSnapshot {
            var snapshot = SystemSnapshot()
            sampleID += 1
            let stamp = SampleStamp(epoch: 1, sampleID: sampleID, capturedAt: now)
            snapshot.sampledAt = now
            snapshot.thermalFrame = ThermalFrame(
                stamp: stamp, cpu: .single(source: "SMC", name: "CPU", value: celsius, stamp: stamp),
                gpu: .single(source: "SMC", name: "GPU", value: celsius, stamp: stamp), pressure: .nominal
            )
            snapshot.power.reportedFanCountIsKnown = true
            snapshot.power.forceTestCapability = .present
            snapshot.power.cpuTemperatureCelsius = celsius
            snapshot.power.gpuTemperatureCelsius = celsius
            snapshot.power.fans = (0..<2).map { index in
                FanUsage(index: index, name: "Fan \(index + 1)", revolutionsPerMinute: 2000, minimumRPM: 1200,
                         maximumRPM: missingRange && index == 1 ? nil : 6000, targetRPM: 2000, isManual: manual)
            }
            snapshot.power.reportedFanCount = 2
            snapshot.power.fanForceTestSet = false
            return snapshot
        }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(3)
            while !condition() {
                guard Date() < deadline else { return XCTFail("等待超时") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await wait { controller.serviceState == .ready }
        controller.update(with: sample(50, manual: false))
        controller.selectPreset(.fallback)
        now += 0.1
        controller.update(with: sample(50, manual: false))
        try await wait { controller.activeMode == .preset(.fallback) && controller.confirmedPercent != nil }
        let confirmed = try XCTUnwrap(controller.confirmedPercent)

        now += 3
        controller.update(with: sample(60, manual: true, missingRange: true))
        try await Task.sleep(for: .milliseconds(300))
        // 目标已经往上走了一步，但硬件还停在原来的转速
        XCTAssertNotEqual(controller.curveOutputPercent.map { Int($0.rounded()) }, Int(confirmed.rounded()))
        XCTAssertEqual(controller.confirmedPercent, confirmed)

        let editor = FanCurveSection(controller: controller, presetID: .fallback, selected: nil, sources: [],
                                     alertCelsius: nil, unit: .celsius, menu: nil)
        editor.refresh()
        let expected = FanitoLocalization.format("Now %d° · Confirmed %d%%", 60, Int(confirmed.rounded()))
        XCTAssertTrue(descendants(NSTextField.self, in: editor.section).contains { $0.stringValue.contains(expected) })
    }

    func testStepperTopHalfStepsUpAndBottomHalfStepsDown() throws {
        let stepper = FanitoStepper(size: NSSize(width: 28, height: 36))
        window.contentView?.addSubview(stepper)
        var steps: [Int] = []
        stepper.onStep = { steps.append($0) }
        func click(y: CGFloat) throws {
            let location = stepper.convert(NSPoint(x: stepper.bounds.midX, y: y), to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
            }
            // 先排好松开事件，按下后的跟踪循环会立刻取到它
            window.postEvent(try event(.leftMouseUp), atStart: false)
            stepper.mouseDown(with: try event(.leftMouseDown))
        }
        // 视图是翻转坐标，y 小的是上半圆
        try click(y: 4)
        try click(y: 32)
        XCTAssertEqual(steps, [1, -1])

        stepper.isEnabled = false
        XCTAssertFalse(stepper.accessibilityPerformIncrement())
        XCTAssertEqual(steps, [1, -1])
    }
}
