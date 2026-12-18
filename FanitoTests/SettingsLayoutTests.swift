import AppKit
import XCTest
@testable import Fanito

private actor SettingsSampler: SnapshotSampler {
    func setPanelVisible(_ isVisible: Bool) {}
    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool
    ) async -> SystemSnapshot { await SystemSnapshot() }
}

@MainActor
final class SettingsLayoutTests: XCTestCase {
    private let suite = "com.seaony.FanitoTests.settingsLayout"
    private var defaults: UserDefaults!
    private var controller: FanController!
    private var monitor: SystemMonitor!

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        controller = FanController(helper: FakeHelper(), serviceManager: FakeServiceManager(), defaults: defaults)
        monitor = SystemMonitor(sampler: SettingsSampler(), defaults: defaults, historyURL: nil,
                                alertMonitor: AlertMonitor(defaults: defaults) { _ in XCTFail("不应发送通知") })
    }

    override func tearDown() async throws {
        monitor.stop()
        monitor = nil
        controller = nil
        defaults.removePersistentDomain(forName: suite)
        FanThermalDemand.set(.init())
    }

    func testPanelDefersStatusItemClickToButton() {
        var overButton = true
        let panel = FanitoPanel(monitor: monitor, fanController: controller,
                                updates: UpdateController(bundle: Bundle(for: Self.self)),
                                isPointerOverStatusItem: { overButton }, openSettings: {})
        monitor.setPanelVisible(true)
        panel.resignKey()
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        XCTAssertTrue(monitor.isPanelVisible)
        XCTAssertTrue(panel.dismiss(), "按钮回调应该收起面板")
        XCTAssertFalse(monitor.isPanelVisible)
        XCTAssertFalse(panel.dismiss(), "下一次点击应允许展开")

        monitor.setPanelVisible(true)
        panel.cancelOperation(nil)
        XCTAssertFalse(monitor.isPanelVisible)
        overButton = false
        monitor.setPanelVisible(true)
        panel.resignKey()
        XCTAssertFalse(monitor.isPanelVisible)
    }

    func testCollapsingMenuSettingsKeepsEnabledReadingsAndStyle() throws {
        defaults.set("temperature", forKey: PreferenceKey.menuBarValue)
        defaults.set("outgoing", forKey: MenuBarValue.network.styleKey)
        let page = DisplaySettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        page.refresh(defaults: defaults)
        let menu = try XCTUnwrap(page.subviews.first as? FanitoFormSection)
        func children(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(children) }
        func disclose(_ key: String) throws {
            let button = try XCTUnwrap(children(menu).compactMap { $0 as? NSButton }
                .first { $0.title == FanitoLocalization.string(key) })
            button.performClick(nil)
        }
        func networkSwitch() -> FanitoSwitch? {
            children(menu).compactMap { $0 as? FanitoSwitch }.first {
                $0.accessibilityLabel() == MenuBarValue.network.title(language: FanitoLocalization.currentLanguage)
            }
        }
        XCTAssertNil(networkSwitch())
        try disclose("Show more")
        let toggle = try XCTUnwrap(networkSwitch())
        toggle.state = .on
        XCTAssertTrue(toggle.sendAction(try XCTUnwrap(toggle.action), to: toggle.target))
        page.refresh(defaults: defaults)
        try disclose("Show less")
        XCTAssertNil(networkSwitch())
        let saved = MenuBarPreferences(defaults)
        XCTAssertEqual(saved.visible, [.temperature, .network])
        XCTAssertEqual(saved.style(for: .network), .outgoing)
        try disclose("Show more")
        XCTAssertEqual(networkSwitch()?.state, .on)
    }

    func testGeneralRefreshPreservesFontPicker() throws {
        let page = GeneralSettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        page.refresh()
        let section = try XCTUnwrap(page.subviews.first as? FanitoFormSection)
        let pickers = section.card.subviews.flatMap(\.subviews).compactMap { $0 as? FanitoMenuPicker }
        let font = try XCTUnwrap(pickers.first { $0.accessibilityLabel() == FanitoLocalization.string("Font") })
        page.refresh()
        XCTAssertTrue(font.isDescendant(of: page))
        XCTAssertTrue(section === page.subviews.first)
    }
}
