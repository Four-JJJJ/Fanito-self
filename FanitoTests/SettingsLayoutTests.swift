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
        func switches() -> [FanitoSwitch] {
            children(menu).compactMap { $0 as? FanitoSwitch }
        }
        func set(_ metric: MenuBarValue, _ state: NSControl.StateValue) throws {
            let title = metric.title(language: FanitoLocalization.currentLanguage)
            let toggle = try XCTUnwrap(switches().first { $0.accessibilityLabel() == title })
            toggle.state = state
            XCTAssertTrue(toggle.sendAction(try XCTUnwrap(toggle.action), to: toggle.target))
            page.refresh(defaults: defaults)
        }
        func checkCollapsed(_ expected: [MenuBarValue]) {
            let labels = expected.map { $0.title(language: FanitoLocalization.currentLanguage) }
            XCTAssertEqual(Set(switches().compactMap { $0.accessibilityLabel() }), Set(labels))
            XCTAssertTrue(switches().allSatisfy { $0.state == .on }, "折叠后仍有关闭的指标")
        }
        checkCollapsed([.temperature])
        try disclose("Show more")
        try set(.network, .on)
        try set(.power, .on)
        XCTAssertEqual(MenuBarPreferences(defaults).visible, [.temperature, .network, .power])
        try disclose("Show less")
        checkCollapsed([.temperature, .network, .power])
        try set(.network, .off)
        checkCollapsed([.temperature, .power])
        try disclose("Show more")
        try set(.network, .on)
        let saved = MenuBarPreferences(defaults)
        XCTAssertEqual(saved.visible, [.temperature, .power, .network])
        XCTAssertEqual(saved.style(for: .network), .outgoing)
        try disclose("Show less")
        try set(.temperature, .off)
        try set(.power, .off)
        try set(.network, .off)
        checkCollapsed([])
        try disclose("Show more")
        try set(.storage, .on)
        try disclose("Show less")
        checkCollapsed([.storage])
        try disclose("Show more")
        for metric in MenuBarValue.allCases where metric != .storage { try set(metric, .on) }
        XCTAssertFalse(children(menu).compactMap { $0 as? NSButton }.contains {
            !$0.isHidden && $0.title == FanitoLocalization.string("Show less")
        })
        try set(.storage, .off)
        try disclose("Show less")
        checkCollapsed(MenuBarValue.allCases.filter { $0 != .storage })
    }

    func testMenuStyleChangePreservesOtherPreviewsAndUpdatesTemperatureIcon() throws {
        defaults.set("temperature", forKey: PreferenceKey.menuBarValue)
        defaults.set(true, forKey: MenuBarValue.network.visibilityKey)
        let page = DisplaySettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        page.refresh(defaults: defaults)
        func children(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(children) }
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(children(page).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        func stylePreview(_ style: MenuBarDisplayStyle, _ metric: MenuBarValue) throws -> MenuBarStrip {
            let tile = try button(style.title(for: metric))
            return try XCTUnwrap(tile.subviews.compactMap { $0 as? MenuBarStrip }.first)
        }
        let bar = try XCTUnwrap(children(page).compactMap { $0 as? MenuBarStrip }.first)
        try button(FanitoLocalization.string("Show more")).performClick(nil)
        bar.onSelect?(.temperature)
        bar.onSelect?(.network)
        let network = try stylePreview(.stacked, .network)
        try button(MenuBarDisplayStyle.value.title(for: .temperature)).performClick(nil)
        page.refresh(defaults: defaults)
        XCTAssertEqual(MenuBarPreferences(defaults).style(for: .temperature), .value)
        XCTAssertTrue(try stylePreview(.stacked, .network) === network, "切换温度样式不应重启网速预览")

        let temperature = try stylePreview(.iconValue, .temperature)
        let before = try XCTUnwrap(temperature.image)
        MenuBarPreferences(defaults).setEnabled(true, for: .fanSpeed, defaults: defaults)
        page.refresh(defaults: defaults)
        XCTAssertFalse(try stylePreview(.iconValue, .temperature).image === before, "开启风扇转速后，温度图标应立即更新")
    }

    func testMenuMetricsStayOpenIndependently() async throws {
        defaults.set("network", forKey: PreferenceKey.menuBarValue)
        defaults.set(true, forKey: MenuBarValue.disk.visibilityKey)
        let page = DisplaySettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        let window = NSPanel(contentRect: NSRect(x: -30000, y: 0, width: 640, height: 640),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let content = SettingsView(frame: try XCTUnwrap(window.contentView).bounds)
        window.contentView = content
        content.page = page
        page.refresh(defaults: defaults)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let menu = try XCTUnwrap(page.subviews.first as? FanitoFormSection)
        func children(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(children) }
        func metricSwitch(_ metric: MenuBarValue) throws -> FanitoSwitch {
            let title = metric.title(language: FanitoLocalization.currentLanguage)
            return try XCTUnwrap(children(menu).compactMap { $0 as? FanitoSwitch }
                .first { $0.accessibilityLabel() == title })
        }
        func point(_ metric: MenuBarValue) throws -> NSPoint {
            let row = try XCTUnwrap(metricSwitch(metric).superview)
            return row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        }
        func send(_ type: NSEvent.EventType, _ location: NSPoint) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        func click(_ metric: MenuBarValue) async throws {
            let location = try point(metric)
            try send(.leftMouseDown, location)
            try send(.leftMouseUp, location)
            try await Task.sleep(for: .milliseconds(320))
        }
        func shows(_ metric: MenuBarValue) -> Bool {
            let title = MenuBarDisplayStyle.both.title(for: metric)
            return children(menu).compactMap { $0 as? NSButton }.contains { $0.title == title }
        }
        let more = try XCTUnwrap(children(menu).compactMap { $0 as? NSButton }
            .first { $0.title == FanitoLocalization.string("Show more") })
        more.performClick(nil)
        try await Task.sleep(for: .milliseconds(320))
        try await click(.network)
        XCTAssertTrue(shows(.network))
        try await click(.disk)
        XCTAssertTrue(shows(.disk))
        XCTAssertTrue(shows(.network), "展开磁盘读写不应收起网络速度")

        let target = try point(.network)
        try send(.leftMouseDown, try point(.disk))
        try send(.leftMouseDragged, target)
        try send(.leftMouseUp, target)
        page.refresh(defaults: defaults)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(MenuBarPreferences(defaults).visible, [.disk, .network])
        XCTAssertTrue(shows(.disk) && shows(.network), "调整顺序应保留已展开的指标")
        try await click(.network)
        XCTAssertFalse(shows(.network))
        XCTAssertTrue(shows(.disk), "单独收起网络速度不应影响磁盘读写")
        try await click(.network)
        let toggle = try metricSwitch(.network)
        func checkSwitchHit() {
            let point = toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil)
            let hit = content.hitTest(content.convert(point, from: nil))
            XCTAssertTrue(hit === toggle || hit?.isDescendant(of: toggle) == true, "移动后的开关仍应能点击")
        }
        checkSwitchHit()
        toggle.performClick(nil)
        page.refresh(defaults: defaults)
        try await Task.sleep(for: .milliseconds(550))
        checkSwitchHit()
        XCTAssertEqual(toggle.state, .off)
        XCTAssertFalse(shows(.network), "关闭开关也要收起详情")
        try await click(.network)
        XCTAssertFalse(shows(.network), "未开启的指标不能展开")
        XCTAssertTrue(shows(.disk))
        toggle.performClick(nil)
        page.refresh(defaults: defaults)
        try await Task.sleep(for: .milliseconds(550))
        checkSwitchHit()
        XCTAssertEqual(toggle.state, .on)
        try await click(.network)
        XCTAssertTrue(shows(.disk) && shows(.network))
    }

    func testMenuDragCommitsOnlyOnDropInsideList() async throws {
        defaults.set(true, forKey: MenuBarValue.fanSpeed.visibilityKey)
        defaults.set(true, forKey: MenuBarValue.temperature.visibilityKey)
        defaults.set(true, forKey: MenuBarValue.power.visibilityKey)
        let page = DisplaySettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        let window = NSPanel(contentRect: NSRect(x: -30000, y: 0, width: 640, height: 640),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let content = SettingsView(frame: try XCTUnwrap(window.contentView).bounds)
        window.contentView = content
        content.page = page
        page.refresh(defaults: defaults)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func children(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(children) }
        let menu = try XCTUnwrap(page.subviews.first as? FanitoFormSection)
        let button = try XCTUnwrap(children(menu).compactMap { $0 as? NSButton }
            .first { $0.title == FanitoLocalization.string("Show more") })
        button.performClick(nil)
        try await Task.sleep(for: .milliseconds(350))
        func point(_ metric: MenuBarValue) throws -> NSPoint {
            let label = metric.title(language: FanitoLocalization.currentLanguage)
            let row = try XCTUnwrap(children(menu).compactMap { $0 as? FanitoSwitch }
                .first { $0.accessibilityLabel() == label }?.superview)
            return row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        }
        func send(_ type: NSEvent.EventType, _ location: NSPoint) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        let original = MenuBarPreferences(defaults).order
        let first = try point(original[0])
        let third = try point(original[2])
        try send(.leftMouseDown, first)
        try send(.leftMouseDragged, third)
        XCTAssertEqual(MenuBarPreferences(defaults).order, original)
        try send(.leftMouseUp, NSPoint(x: -1, y: third.y))
        XCTAssertEqual(MenuBarPreferences(defaults).order, original)
        try send(.leftMouseDown, first)
        try send(.leftMouseDragged, third)
        try send(.leftMouseDragged, first)
        try send(.leftMouseUp, first)
        XCTAssertEqual(MenuBarPreferences(defaults).order, original)

        try send(.leftMouseDown, first)
        try send(.leftMouseDragged, third)
        try send(.leftMouseUp, third)
        let moved = MenuBarPreferences(defaults).order
        XCTAssertEqual(moved[2], original[0])
        XCTAssertEqual(moved.filter { $0 != original[0] }, Array(original.dropFirst()))
        page.refresh(defaults: defaults)
        try send(.leftMouseDown, try point(original[0]))
        try send(.leftMouseDragged, first)
        try send(.leftMouseUp, first)
        XCTAssertEqual(MenuBarPreferences(defaults).order, original)
    }

    func testMenuDisclosureRespondsToMouseAfterExpansion() async throws {
        let page = DisplaySettings(monitor: monitor, fanController: controller,
                                   updates: UpdateController(bundle: Bundle(for: Self.self)))
        let window = NSPanel(contentRect: NSRect(x: -30000, y: 0, width: 640, height: 640),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let content = SettingsView(frame: try XCTUnwrap(window.contentView).bounds)
        window.contentView = content
        content.page = page
        page.heightDidChange = { [weak window] height, animate in
            guard let window else { return }
            var frame = window.frame
            frame.size.height = min(640, height)
            frame.origin.y = window.frame.maxY - frame.height
            window.setFrame(frame, display: true, animate: animate && window.isVisible)
        }
        page.refresh(defaults: defaults)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func children(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(children) }
        func click(_ key: String) throws {
            let button = try XCTUnwrap(children(page).compactMap { $0 as? NSButton }
                .first { $0.title == FanitoLocalization.string(key) })
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            let hit = content.hitTest(content.convert(point, from: nil))
            // performClick 会绕过父视图的命中测试，按钮即使点不到也能通过。
            XCTAssertTrue(hit === button, "点击 \(key) 没有命中按钮")
            guard hit === button else { return }
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            window.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
        }
        try await Task.sleep(for: .milliseconds(100))
        try click("Show more")
        try await Task.sleep(for: .milliseconds(500))
        page.scroll(NSPoint(x: 0, y: page.bounds.maxY))
        try click("Show less")
        try await Task.sleep(for: .milliseconds(500))
        // 第二轮在动画还没结束时反向点击。
        try click("Show more")
        try await Task.sleep(for: .milliseconds(80))
        try click("Show less")
        try await Task.sleep(for: .milliseconds(60))
        try click("Show more")
        try await Task.sleep(for: .milliseconds(500))
        try click("Show less")
        try await Task.sleep(for: .milliseconds(500))
        let menu = try XCTUnwrap(page.subviews.first as? FanitoFormSection)
        XCTAssertTrue(children(menu).compactMap { $0 as? NSButton }.contains { $0.title == FanitoLocalization.string("Show more") })
        XCTAssertFalse(children(menu).compactMap { $0 as? FanitoSwitch }.contains {
            $0.accessibilityLabel() == MenuBarValue.network.title(language: FanitoLocalization.currentLanguage)
        })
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

    func testPanelReleasesWithoutRetainCycleOnDismiss() throws {
        var dismissed = 0
        weak var weakPanel: FanitoPanel?
        autoreleasepool {
            var panel: FanitoPanel? = FanitoPanel(
                monitor: monitor, fanController: controller,
                updates: UpdateController(bundle: Bundle(for: Self.self)),
                isPointerOverStatusItem: { false },
                openSettings: {},
                onDismiss: { dismissed += 1 }
            )
            weakPanel = panel
            monitor.setPanelVisible(true)
            XCTAssertTrue(panel?.dismiss() == true)
            XCTAssertEqual(dismissed, 1)
            panel?.close()
            panel?.contentView = nil
            panel = nil
        }
        XCTAssertNil(weakPanel, "关闭并释放面板后不应存在循环引用")
    }

    func testSettingsWindowReleasesWindowAfterClose() async throws {
        let settings = SettingsWindowController(
            monitor: monitor, fanController: controller,
            updates: UpdateController(bundle: Bundle(for: Self.self))
        )
        weak var weakWindow: NSWindow?
        autoreleasepool {
            settings.open(activate: false)
            let window = settings.loadedWindow
            XCTAssertNotNil(window)
            weakWindow = window
            window?.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window?.orderBack(nil)
            window?.close()
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(settings.loadedWindow, "设置窗口关闭后应释放窗口实例")
        XCTAssertNil(weakWindow, "设置窗口关闭后不应被强引用残留")

        settings.open(activate: false)
        XCTAssertNotNil(settings.loadedWindow, "再次打开应能重新创建设置窗口")
        settings.loadedWindow?.close()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(settings.loadedWindow)
    }
}
