import AppKit
import XCTest
@testable import Fanito

private actor SettingsSampler: SystemSampling {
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

    func testMenuClickAlreadyHandledByPanelDismissalDoesNotReopen() throws {
        let panel = FanitoPanel(monitor: monitor, fanController: controller,
                                updates: UpdateController(bundle: Bundle(for: Self.self))) {}
        func click(_ type: NSEvent.EventType, _ timestamp: TimeInterval) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: timestamp,
                                            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown] {
            monitor.setPanelVisible(true)
            let second = try click(type, ProcessInfo.processInfo.systemUptime)
            XCTAssertFalse(panel.shouldPresent(for: second))
            panel.resignKey()
            XCTAssertFalse(monitor.isPanelVisible)
            XCTAssertFalse(panel.shouldPresent(for: second))
            let third = try click(type, ProcessInfo.processInfo.systemUptime + 0.001)
            XCTAssertTrue(panel.shouldPresent(for: third))
        }
        XCTAssertTrue(panel.shouldPresent(for: nil))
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

    func testDisplayDisclosureMovesFollowingSectionsWithoutReplacingControls() async throws {
        let page = DisplaySettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        func select(_ value: MenuBarValue) {
            defaults.set(value.rawValue, forKey: PreferenceKey.menuBarValue)
            page.refresh(defaults: defaults)
        }
        select(.fanSpeed)
        let window = NSPanel(contentRect: NSRect(x: -30000, y: -30000, width: 640, height: 800),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView?.addSubview(page)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let section = try XCTUnwrap(page.subviews.first as? FanitoFormSection)
        let grid = try XCTUnwrap(page.subviews.last as? SettingsGrid)
        let rows = section.card.subviews.compactMap { $0 as? FanitoSideRow }
        let fans = try XCTUnwrap(rows.last)
        let initial = grid.frame
        let height = page.frame.height
        let collapsedY = initial.minY - max(28, fans.frame.height) - 16.5
        func waitForLayout(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition() {
                guard ContinuousClock.now < deadline else { return XCTFail("设置区块未到达目标位置") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        select(.power)
        try await waitForLayout { fans.isHidden && grid.frame.minY == collapsedY }
        XCTAssertEqual(fans.alphaValue, 0)
        XCTAssertEqual(page.frame.height, grid.frame.maxY + 16)
        select(.temperature)
        XCTAssertTrue(fans.isHidden)
        select(.fanSpeed)
        try await waitForLayout { grid.frame == initial && fans.alphaValue == 1 }
        XCTAssertTrue(fans.isDescendant(of: page))
        XCTAssertTrue(grid.superview === page)
        XCTAssertEqual(section.frame.maxY + 20, grid.frame.minY)
        XCTAssertEqual(page.frame.height, height)
        XCTAssertEqual(fans.bounds.size, fans.frame.size)

        // 正在收起时切回，旧的完成回调不能把已展开的选项隐藏。
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        select(.temperature)
        try await waitForLayout { grid.frame.minY < initial.minY && grid.frame.minY > collapsedY }
        select(.fanSpeed)
        try await waitForLayout { grid.frame == initial && fans.alphaValue == 1 }
        XCTAssertFalse(fans.isHidden)
        XCTAssertEqual(page.frame.height, height)
    }
}
