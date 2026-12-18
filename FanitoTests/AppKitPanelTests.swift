import AppKit
import SwiftUI
import XCTest
@testable import Fanito

@MainActor
final class AppKitPanelTests: XCTestCase {
    func testFanReadoutSpinsOnlyTheBlades() throws {
        let graphic = FanReadoutGraphic()
        let layers = try XCTUnwrap(graphic.layer?.sublayers)
        let housing = try XCTUnwrap(layers.first)
        let rotor = try XCTUnwrap(layers.last)
        graphic.update(rpm: 3000, active: true)
        XCTAssertNil(housing.animation(forKey: "spin"))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertNil(rotor.animation(forKey: "spin"))
        } else {
            XCTAssertNotNil(rotor.animation(forKey: "spin"))
        }
        graphic.update(rpm: 0, active: true)
        XCTAssertNil(rotor.animation(forKey: "spin"))
    }

    func testMenuBarFanKeepsHubStillAndPausesRotor() throws {
        let overlay = MenuBarMotionOverlayView()
        let placement = MenuBarFanPlacement(origin: 0, turnsPerSecond: 1.5)
        overlay.update(placement, isPaused: false, surface: .activeMenuBar)
        let hub = try XCTUnwrap(overlay.layer?.sublayers?.first?.mask as? CAShapeLayer)
        let rotor = try XCTUnwrap(hub.sublayers?.first)
        XCTAssertNil(hub.animation(forKey: "spin"))
        XCTAssertNotNil(rotor.animation(forKey: "spin"))
        XCTAssertTrue(try XCTUnwrap(rotor.contents) as AnyObject === FanReadoutGraphic.rotorImage)
        XCTAssertEqual(rotor.speed, 1.5)
        overlay.update(placement, isPaused: true)
        XCTAssertEqual(rotor.speed, 0)
        overlay.update(placement, isPaused: false, surface: .inactiveMenuBar)
        XCTAssertEqual(rotor.speed, 0)
        XCTAssertEqual(rotor.timeOffset, 0)
    }

    func testNetworkWaveResumesFromItsRestingImage() throws {
        let pulse = MenuBarNetworkPulse()
        func update(_ rate: Double) {
            pulse.update(.init(origin: 0, direction: .upload, bytesPerSecond: rate),
                         isPaused: false, tint: NSColor.white.cgColor, surface: .preview)
        }
        update(80_000)
        update(0)
        let restingImage = try XCTUnwrap(pulse.glyph.contents) as! CGImage
        let resting = try XCTUnwrap(restingImage.dataProvider?.data)
        update(12_000)
        let wave = try XCTUnwrap(pulse.glyph.animation(forKey: "wave") as? CAKeyframeAnimation)
        let frames = try XCTUnwrap(wave.values as? [CGImage])
        let first = Int(pulse.glyph.timeOffset / wave.duration * Double(frames.count))
        let resumed = try XCTUnwrap(frames.indices.contains(first) ? frames[first].dataProvider?.data : nil)
        XCTAssertTrue(CFEqual(resumed, resting), "恢复播放的首帧必须与静止图一致")
    }

    func testNetworkWaveCancelsPendingAccelerationOnPauseAndIdle() async throws {
        let pulse = MenuBarNetworkPulse()
        func update(_ rate: Double, paused: Bool = false) {
            pulse.update(.init(origin: 0, direction: .download, bytesPerSecond: rate),
                         isPaused: paused, tint: NSColor.white.cgColor, surface: .preview)
        }

        update(1_000)
        let initial = pulse.glyph.speed
        update(20_000_000)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertGreaterThan(pulse.glyph.speed, initial)

        update(2_000)
        update(2_000, paused: true)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(pulse.glyph.speed, 0)

        update(20_000_000)
        update(0)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(pulse.glyph.speed, 0)
        XCTAssertNil(pulse.glyph.animation(forKey: "wave"))
    }

    func testStackedNetworkPulseStopsAndDoesNotResumeAfterStyleChange() async throws {
        let pulse = MenuBarNetworkPulse()
        func update(_ rate: Double, stacked: Bool = true) {
            pulse.update(.init(origin: 0, direction: .upload, bytesPerSecond: rate, stacked: stacked),
                         isPaused: false, tint: NSColor.white.cgColor, surface: .preview)
        }

        update(800_000)
        XCTAssertGreaterThan(pulse.glyph.speed, 0)
        update(0)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertGreaterThan(pulse.glyph.speed, 0, "流量归零时应当平滑减速")
        let deadline = ContinuousClock.now + .seconds(3)
        while pulse.glyph.speed != 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(pulse.glyph.speed, 0)
        update(2_100_000)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertGreaterThan(pulse.glyph.speed, 0)
        update(0, stacked: false)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(pulse.glyph.speed, 0)
        XCTAssertNil(pulse.glyph.animation(forKey: "wave"))
    }

    func testNetworkPulseReleasesSharedFramesWhenIdle() async throws {
        let first = MenuBarNetworkPulse()
        let second = MenuBarNetworkPulse()
        func update(_ pulse: MenuBarNetworkPulse, _ rate: Double, stacked: Bool = false) {
            pulse.update(.init(origin: 0, direction: .download, bytesPerSecond: rate, stacked: stacked),
                         isPaused: false, tint: NSColor.white.cgColor, surface: .preview)
        }

        update(first, 50_000)
        update(second, 50_000)
        XCTAssertTrue(MenuBarNetworkPulse.hasCachedWaveFrames)
        update(first, 0)
        XCTAssertTrue(MenuBarNetworkPulse.hasCachedWaveFrames, "仍有播放者时应保持共享帧缓存")
        update(second, 0)
        XCTAssertFalse(MenuBarNetworkPulse.hasCachedWaveFrames, "全部停播后应释放横排网速帧缓存")

        let host = CALayer()
        let stacked = MenuBarNetworkPulse()
        host.addSublayer(stacked)
        update(stacked, 200_000, stacked: true)
        let deadline = ContinuousClock.now + .seconds(3)
        while !MenuBarNetworkPulse.hasCachedStreamFrames && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(MenuBarNetworkPulse.hasCachedStreamFrames)
        stacked.removeFromSuperlayer()
        XCTAssertFalse(MenuBarNetworkPulse.hasCachedStreamFrames, "移出图层后应释放双层网速帧缓存")
    }

    func testRPMUsesOneSwiftUIHostAcrossUpdates() throws {
        let card = FanReadoutCard(frame: NSRect(x: 0, y: 0, width: 172, height: FanReadoutCard.height))
        let host = try XCTUnwrap(card.subviews.compactMap { $0 as? NSHostingView<NumericReadout> }.first)
        for rpm in [2871, 2872, 2900, 0] {
            let fan = FanUsage(index: 0, name: "Fan", revolutionsPerMinute: Double(rpm), minimumRPM: 1000, maximumRPM: 5000)
            card.update(fan: fan, count: 1, target: nil, mirrored: false, active: false)
            XCTAssertTrue(host.superview === card)
            XCTAssertEqual(host.rootView.value, String(rpm))
            XCTAssertTrue(card.accessibilityLabel()?.contains("\(rpm) rpm") == true)
        }
    }

    func testNumericReadoutRecolorsUnchangedValues() {
        let label = NumericLabel(font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        label.setNumericText("9°")
        label.setNumericText("9°", color: .systemGreen)
        XCTAssertEqual(label.rootView.color, .systemGreen)
    }

    func testPanelStaysOnSecondaryDisplayAndGrowsDownward() {
        let screen = NSRect(x: -1600, y: 50, width: 1600, height: 950)
        let anchor = NSPoint(x: -20, y: 995)
        let panel = FanitoPanel.panelFrame(anchor: anchor, visible: screen, height: 730)
        XCTAssertTrue(screen.contains(panel))
        let taller = FanitoPanel.panelFrame(anchor: anchor, visible: screen, height: 820)
        XCTAssertEqual(taller.maxY, panel.maxY)
        XCTAssertEqual(taller.minX, panel.minX)
        XCTAssertTrue(screen.contains(FanitoPanel.panelFrame(anchor: NSPoint(x: -1590, y: 995), visible: screen, height: 730)))
    }

    func testSegmentRebuildKeepsSelectionAndDispatchesOnlyUserActions() throws {
        let picker = PanelSegments(style: .mode)
        picker.frame = NSRect(x: 0, y: 0, width: 368, height: 28)
        var actions: [Int] = []
        picker.onSelect = { actions.append($0) }
        picker.update(titles: ["Auto", "Balanced", "Manual"], selected: 1, opening: true)
        picker.update(titles: ["Auto", "Balanced", String(repeating: "Custom", count: 12), "Manual"], selected: 2)
        let row = try XCTUnwrap((picker.subviews.first as? NSScrollView)?.documentView)
        let buttons = row.subviews.compactMap { $0 as? PanelButton }
        XCTAssertEqual(buttons.filter(\.selected).map(\.title), [String(repeating: "Custom", count: 12)])
        XCTAssertTrue(actions.isEmpty)
        try XCTUnwrap(buttons.last).performClick(nil)
        XCTAssertEqual(actions, [3])
    }

    func testManualSliderStaysVisibleAfterReversingTheTransition() async throws {
        let card = FanReadoutCard(frame: NSRect(x: 0, y: 0, width: 172, height: FanReadoutCard.height))
        let fan = FanUsage(index: 0, name: "Fan", revolutionsPerMinute: 2000, minimumRPM: 1000, maximumRPM: 5000)
        let window = NSPanel(contentRect: NSRect(x: -30000, y: -30000, width: 172, height: 87),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = card
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func update(_ percent: Double?, animated: Bool) {
            card.update(fan: fan, count: 1, target: nil, mirrored: false, active: false,
                        manualPercent: percent, animateModeChange: animated)
        }
        update(40, animated: false)
        update(nil, animated: true)
        try await Task.sleep(for: .milliseconds(100))
        update(72, animated: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(card.slider.isHidden)
        XCTAssertEqual(card.slider.alphaValue, 1, accuracy: 0.001)
        XCTAssertEqual(card.slider.doubleValue, 72)
    }

    func testRangeSelectionSelectsOnlyTheChosenButton() throws {
        let picker = PanelSegments(style: .range)
        let titles = ["10 min", "30 min", "1 h"]
        picker.update(titles: titles, selected: 0)
        let row = try XCTUnwrap(picker.subviews.first)
        let buttons = row.subviews.compactMap { $0 as? PanelButton }
        XCTAssertEqual(buttons.count, 3)
        for index in [2, 1, 0] {
            picker.update(titles: titles, selected: index, opening: true)
            XCTAssertEqual(buttons.filter(\.selected), [buttons[index]])
        }
    }
}
