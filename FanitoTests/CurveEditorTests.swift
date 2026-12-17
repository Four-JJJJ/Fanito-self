import AppKit
import XCTest
@testable import Fanito

private actor CurveSampler: SystemSampling {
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

    func testFahrenheitEditorUsesWholeCelsiusStepsAndKeepsNeighbourSpacing() throws {
        let controller = page.fanController
        let original = controller.curve(for: .fallback)
        let editor = FanCurveSection(
            controller: controller, presetID: .fallback, selected: nil, sources: [(.maxChip, "CPU / GPU")],
            alertCelsius: 80, unit: .fahrenheit, menu: nil
        )
        editor.refresh()
        let input = try XCTUnwrap(descendants(NSTextField.self, in: editor.section).first {
            $0.isEditable && $0.accessibilityLabel()?.contains("°F") == true
        })
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: editor.section).first)
        let handle = try XCTUnwrap(canvas.subviews.min { $0.frame.midX < $1.frame.midX })
        XCTAssertEqual(input.stringValue, "104")
        XCTAssertEqual(handle.toolTip, "104°F, 0%")
        XCTAssertEqual(controller.curve(for: .fallback), original)

        func enter(_ text: String) {
            input.stringValue = text
            input.delegate?.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: input))
        }
        enter("105")
        XCTAssertEqual(controller.curve(for: .fallback).points.first?.celsius, 41)
        XCTAssertEqual(input.stringValue, "106")
        let stepper = try XCTUnwrap(input.superview?.subviews.compactMap { $0 as? FanitoStepper }.first)
        XCTAssertTrue(stepper.accessibilityPerformIncrement())
        XCTAssertEqual(controller.curve(for: .fallback).points.first?.celsius, 42)
        XCTAssertEqual(input.stringValue, "108")
        enter(String(Int.max))
        XCTAssertEqual(controller.curve(for: .fallback).points.first?.celsius, 54)
        XCTAssertEqual(input.stringValue, "129")
        XCTAssertEqual(controller.curve(for: .fallback).points.dropFirst(), original.points.dropFirst())
    }

    func testSensorRefreshDoesNotSubmitPartialSpeedBeforePresetSwitch() throws {
        let controller = page.fanController
        let original = controller.curve(for: .fallback)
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
        XCTAssertEqual(controller.curve(for: .fallback).points.first?.percent, 80)
        XCTAssertEqual(controller.customPresets.first?.curve, original)
    }

    func testServiceRefreshDoesNotInterruptPointDrag() throws {
        let controller = page.fanController
        let original = controller.curve(for: .fallback)
        let canvas = try XCTUnwrap(descendants(FanCurveCanvas.self, in: page).first)
        let handle = try XCTUnwrap(canvas.subviews.min { $0.frame.midX < $1.frame.midX })
        let origin = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, offset: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: origin.x, y: origin.y + offset),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        handle.mouseDown(with: try event(.leftMouseDown, offset: 0))
        handle.mouseDragged(with: try event(.leftMouseDragged, offset: 91))
        service.status = .requiresApproval
        controller.refreshServiceStatus()
        page.refresh()
        XCTAssertTrue(canvas.window === window)
        XCTAssertEqual(controller.curve(for: .fallback), original)
        handle.mouseUp(with: try event(.leftMouseUp, offset: 91))
        XCTAssertEqual(controller.curve(for: .fallback).points.first?.percent, 50)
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
