import AppKit
import SwiftUI
import XCTest
@testable import Fanito

@MainActor
final class AppKitPanelTests: XCTestCase {
    func testSettingsUseSystemAccentWithoutAnAppOverride() {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "NSAccentColorName"))
        XCTAssertEqual(FanitoSettingsTheme.accent, NSColor.controlAccentColor)
        XCTAssertEqual(FanitoSettingsTheme.focus, NSColor.keyboardFocusIndicatorColor)
    }

    func testFanReadoutSpinsOnlyTheBlades() throws {
        let graphic = FanReadoutGraphic()
        let layers = try XCTUnwrap(graphic.layer?.sublayers)
        XCTAssertEqual(layers.count, 2)
        let housing = try XCTUnwrap(layers.first)
        let rotor = try XCTUnwrap(layers.last)
        XCTAssertNotNil(housing.contents)
        XCTAssertNotNil(rotor.contents)
        graphic.update(rpm: 3000, active: true)
        XCTAssertNil(housing.animation(forKey: "spin"))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertNil(rotor.animation(forKey: "spin"))
        } else {
            XCTAssertNotNil(rotor.animation(forKey: "spin"))
            XCTAssertEqual(rotor.speed, 1.5)
        }
        graphic.update(rpm: 0, active: true)
        XCTAssertNil(rotor.animation(forKey: "spin"))
    }

    func testMenuBarFanHasNoRingAndKeepsHubStill() throws {
        let overlay = MenuBarFanOverlayView()
        let placement = MenuBarFanPlacement(origin: 0, turnsPerSecond: 1.5)
        overlay.update(placement, isPaused: false, surface: .activeMenuBar)
        let hub = try XCTUnwrap(overlay.layer?.sublayers?.first?.mask as? CAShapeLayer)
        let rotor = try XCTUnwrap(hub.sublayers?.first)
        let outline = try XCTUnwrap(hub.path)
        XCTAssertTrue(outline.contains(CGPoint(x: 8, y: 8), using: .evenOdd))
        XCTAssertFalse(outline.contains(CGPoint(x: 8, y: 0.5), using: .evenOdd))
        XCTAssertNil(hub.animation(forKey: "spin"))
        XCTAssertNotNil(rotor.animation(forKey: "spin"))
        XCTAssertTrue(try XCTUnwrap(rotor.contents) as AnyObject === FanReadoutGraphic.rotorImage)
        XCTAssertEqual(rotor.speed, 1.5)
        overlay.update(placement, isPaused: true)
        XCTAssertEqual(rotor.speed, 0)
        overlay.update(placement, isPaused: false, surface: .inactiveMenuBar)
        XCTAssertEqual(rotor.speed, 0)
        XCTAssertEqual(rotor.timeOffset, 0)
        XCTAssertNotNil(SettingsSection.fans.icon?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular)))
    }

    func testFanSpeedBarUsesActualRPMAndNeutralColorsInBothAppearances() throws {
        let card = FanReadoutCard(frame: NSRect(x: 0, y: 0, width: 172, height: FanReadoutCard.height))
        let fan = FanUsage(index: 0, name: "Fan", revolutionsPerMinute: 2000, minimumRPM: 1000, maximumRPM: 5000)
        card.update(fan: fan, count: 1, target: 4000, mirrored: false, active: false)
        let track = try XCTUnwrap(card.layer?.sublayers?.first { $0.frame.height == 6 })
        let fill = try XCTUnwrap(track.sublayers?.first)
        let marker = try XCTUnwrap(card.layer?.sublayers?.first { $0.frame.width == 2 && $0.frame.height == 12 })
        XCTAssertEqual(fill.frame.width, 43, accuracy: 0.01)
        XCTAssertEqual(marker.frame.midX, fill.frame.maxX, accuracy: 0.01)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            card.appearance = appearance
            appearance.performAsCurrentDrawingAppearance {
                XCTAssertEqual(fill.backgroundColor, FanitoPalette.foreground.opacity(0.7).cgColor)
                XCTAssertEqual(marker.backgroundColor, FanitoPalette.foreground.cgColor)
            }
        }
    }

    func testManualMarkerTracksTargetWhileFillShowsMeasuredRPM() throws {
        let card = FanReadoutCard(frame: NSRect(x: 0, y: 0, width: 164, height: FanReadoutCard.height))
        let fan = FanUsage(index: 0, name: "Left fan", revolutionsPerMinute: 2000, minimumRPM: 1000, maximumRPM: 5000)
        card.update(fan: fan, count: 2, target: 4000, mirrored: false, active: false)
        let marker = try XCTUnwrap(card.layer?.sublayers?.first { $0.frame.size == NSSize(width: 2, height: 12) })
        let track = try XCTUnwrap(card.layer?.sublayers?.first { $0.frame.height == 6 })
        let fill = try XCTUnwrap(track.sublayers?.first)
        card.update(fan: fan, count: 2, target: 4000, mirrored: false, active: false, manualPercent: 75)
        XCTAssertFalse(marker.isHidden)
        XCTAssertEqual(marker.frame.midX, 123, accuracy: 0.01)
        XCTAssertEqual(fill.frame.width, 41, accuracy: 0.01)
        card.preview(51, for: fan)
        XCTAssertEqual(marker.frame.midX, 83.64, accuracy: 0.01)
        for value in [0.0, 100.0] {
            card.preview(value, for: fan)
            XCTAssertEqual(marker.frame.midX, value == 0 ? 1 : 163)
        }
        card.update(fan: fan, count: 2, target: nil, mirrored: false, active: false)
        XCTAssertEqual(marker.frame.midX, fill.frame.maxX)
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

    func testAlertThresholdFillsItsFixedHeightWithoutClipping() {
        let value = NumericLabel(font: .monospacedDigitSystemFont(ofSize: 24, weight: .semibold))
        let frame = NSRect(x: 180, y: 14, width: 94, height: 32)
        value.frame = frame
        for text in ["85%", "100°C", "212°F"] {
            value.setNumericText(text, fit: false)
            XCTAssertEqual(value.frame, frame)
            XCTAssertLessThanOrEqual(value.intrinsicContentSize.height, frame.height)
            XCTAssertLessThanOrEqual(value.intrinsicContentSize.width, frame.width)
        }
    }

    func testNumericReadoutResizesAndRecolorsUnchangedValues() {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let label = NumericLabel(font: font)
        for text in ["0", "42%", "100%", "9°"] {
            label.setNumericText(text)
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            XCTAssertEqual(label.bounds.width, width + 4, accuracy: 1)
            XCTAssertGreaterThan(label.bounds.height, 0)
        }
        label.setNumericText("9°", color: .systemGreen)
        XCTAssertEqual(label.rootView.color, .systemGreen)
    }

    func testPanelExpandsDownwardOnSecondaryDisplay() {
        let screen = NSRect(x: -1600, y: 50, width: 1600, height: 950)
        let anchor = NSPoint(x: -20, y: 995)
        let panel = FanitoPanel.panelFrame(anchor: anchor, visible: screen, height: 730)
        XCTAssertEqual(panel, NSRect(x: -400, y: 265, width: 400, height: 730))
        let taller = FanitoPanel.panelFrame(anchor: anchor, visible: screen, height: 820)
        XCTAssertEqual(taller.maxY, panel.maxY)
        XCTAssertEqual(taller.minX, panel.minX)
        XCTAssertEqual(FanitoPanel.panelFrame(anchor: NSPoint(x: -1590, y: 995),
                                              visible: screen, height: 730).minX, screen.minX)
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
        XCTAssertEqual(card.slider.bounds.width, card.frame.width, accuracy: 0.01)
    }

    func testRangeSelectionKeepsButtonsAndHighlightAligned() throws {
        let picker = PanelSegments(style: .range)
        let titles = ["10 min", "30 min", "1 h"]
        picker.update(titles: titles, selected: 0)
        let row = try XCTUnwrap(picker.subviews.first)
        let buttons = row.subviews.compactMap { $0 as? PanelButton }
        XCTAssertEqual(buttons.count, 3)
        for index in [2, 1, 0] {
            picker.update(titles: titles, selected: index, opening: true)
            XCTAssertEqual(buttons.filter(\.selected), [buttons[index]])
            XCTAssertEqual(row.subviews.first?.frame, buttons[index].frame)
        }
    }

    func testOnlyLiveSettingsPagesRequireFastSampling() {
        XCTAssertEqual(SettingsSection.allCases.filter(\.needsLiveData), [.fans, .display, .alerts])
    }
}
