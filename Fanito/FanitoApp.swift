import AppKit
import Combine

@MainActor
final class FanitoAppDelegate: NSObject, NSApplicationDelegate {
    private let monitor = SystemMonitor()
    private let fanController = FanController()
    private lazy var updates = UpdateController()
    private var statusItem: NSStatusItem!
    private var label: MenuBarStatusLabel?
    private var panel: FanitoPanel?
    private var panelReleaseTask: Task<Void, Never>?
    private var settings: SettingsWindowController?
    private var subscriptions: Set<AnyCancellable> = []
    private var mouseMovedMonitor: Any?
    private var menuLanguage: AppLanguage?
    private static let panelIdleReleaseDelay: Duration = .seconds(30)

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLifecycleLog.recordLaunch()
        LocalDiagnostics.shared.start()
        monitor.connect(fanController)
        monitor.$showsLiveData.sink { [weak fanController] in
            fanController?.setShowsLiveData($0)
        }.store(in: &subscriptions)
        MenuBarPreferences.pinDefaultMetric()
        applyPreferences()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            label = MenuBarStatusLabel(monitor: monitor, button: button)
            AlertMonitor.onOpenPanel = { [weak self, weak button] in
                guard let button else { return }
                self?.presentPanel(button)
            }
        }
        settings = SettingsWindowController(monitor: monitor, fanController: fanController, updates: updates)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyPreferences() }
            .store(in: &subscriptions)
        installMouseMovedRouting()
        // 再次启动 Fanito（比如从 DMG 里）时，由新进程通知这里打开设置窗口
        DistributedNotificationCenter.default().addObserver(
            forName: SingleInstance.openSettingsNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.openSettings() }
        }
    }

    @objc private func togglePanel(_ sender: NSStatusBarButton) {
        if panel?.dismiss() == true { return }
        presentPanel(sender)
    }

    private func presentPanel(_ sender: NSStatusBarButton) {
        panelReleaseTask?.cancel()
        panelReleaseTask = nil
        // 面板按需创建，字体变化后连同已测量的布局和图表标签一起更新。
        if panel == nil || panel?.fontFamily != FanitoFont.family {
            releasePanel()
            panel = makePanel()
        }
        panel?.present(from: sender)
    }

    private func makePanel() -> FanitoPanel {
        FanitoPanel(
            monitor: monitor, fanController: fanController, updates: updates,
            isPointerOverStatusItem: { [weak self] in self?.label?.isPointerOverStatusItem == true },
            openSettings: { [weak self] in self?.openSettings() },
            onDismiss: { [weak self] in self?.schedulePanelRelease() }
        )
    }

    /// 短时间内反复点开面板复用现有窗口；闲置后释放窗口及其玻璃图层和宿主视图树。
    private func schedulePanelRelease() {
        panelReleaseTask?.cancel()
        panelReleaseTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.panelIdleReleaseDelay) } catch { return }
            guard let self, !monitor.isPanelVisible else { return }
            releasePanel()
        }
    }

    private func releasePanel() {
        panelReleaseTask?.cancel()
        panelReleaseTask = nil
        guard let existing = panel else { return }
        existing.close()
        existing.contentView = nil
        panel = nil
    }

    @objc private func openSettings() {
        settings?.open()
        panel?.dismiss()
    }

    @objc private func refresh() { monitor.refresh(forceSlowMetrics: true) }

    @objc private func checkForUpdates() {
        panel?.dismiss()
        updates.checkForUpdates()
    }

    private func applyPreferences() {
        let defaults = UserDefaults.standard
        switch AppAppearance(rawValue: defaults.string(forKey: PreferenceKey.appearance) ?? "system") ?? .system {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        monitor.setSamplingInterval(defaults.object(forKey: PreferenceKey.samplingInterval) as? Double ?? 0.5)
        let showDock = defaults.bool(forKey: PreferenceKey.showDockIcon) || settings?.loadedWindow?.isVisible == true
        let policy: NSApplication.ActivationPolicy = showDock ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
        if menuLanguage != FanitoLocalization.currentLanguage {
            menuLanguage = FanitoLocalization.currentLanguage
            installMenu()
        }
    }

    private func installMenu() {
        let main = NSMenu()
        func submenu(_ name: String) -> NSMenu {
            let menu = NSMenu(title: FanitoLocalization.string(name))
            main.addItem(withTitle: menu.title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let app = submenu("Fanito")
        app.addItem(withTitle: FanitoLocalization.string("About Fanito"),
                    action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: FanitoLocalization.string("Check for Updates"),
                    action: #selector(checkForUpdates), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: FanitoLocalization.string("Settings"),
                    action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: FanitoLocalization.string("Hide Fanito"),
                    action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: FanitoLocalization.string("Quit Fanito"),
                    action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("File")
        file.addItem(withTitle: FanitoLocalization.string("Refresh"),
                     action: #selector(refresh), keyEquivalent: "r").target = self
        file.addItem(withTitle: FanitoLocalization.string("Close"),
                     action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("Edit")
        for (title, key, action) in [("Undo", "z", "undo:"), ("Redo", "Z", "redo:"),
                                     ("Cut", "x", "cut:"), ("Copy", "c", "copy:"), ("Paste", "v", "paste:"),
                                     ("Select All", "a", "selectAll:")] {
            edit.addItem(withTitle: FanitoLocalization.string(title), action: NSSelectorFromString(action), keyEquivalent: key)
        }
        NSApp.mainMenu = main
    }

    /// 菜单栏图标被刘海或过多图标挤掉时，再次打开 App 就进设置窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        panelReleaseTask?.cancel()
        LocalDiagnostics.shared.stop()
        AppLifecycleLog.recordNormalExit()
        if let mouseMovedMonitor { NSEvent.removeMonitor(mouseMovedMonitor) }
    }

    /// 鼠标在面板、设置窗口上移动时直接交给这个窗口，不走系统的广播。
    /// 系统会把移动事件也发给「在后台收鼠标移动」的窗口，菜单栏图标的副本窗口会卡在这个状态，
    /// 每次移动都把光标设回箭头，和悬停设的小手来回抢，光标就闪。
    private func installMouseMovedRouting() {
        mouseMovedMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, let window = event.window, window.isVisible,
                      window === self.panel || window === self.settings?.loadedWindow else { return false }
                window.sendEvent(event)
                return true
            }
            return handled ? nil : event
        }
    }

    /// 退出前先把风扇交还 macOS；交还要等服务回复，所以先回 terminateLater，结果出来再答复。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 注销、关机、重启发来的退出带原因（kAEQuitAll / kAEShutDown / kAERestart / kAEReallyLogOut），这时不弹提示。
        // 头文件把它定义成参数，常见写法按属性读，两处都看
        let quitEvent = NSAppleEventManager.shared().currentAppleEvent
        let isSystemShutdown = quitEvent?.paramDescriptor(forKeyword: kAEQuitReason) != nil
            || quitEvent?.attributeDescriptor(forKeyword: kAEQuitReason) != nil
        var immediate: Bool?
        var isWaiting = false
        fanController.handBackBeforeQuit(isSystemShutdown: isSystemShutdown,
                                         requiresConfirmation: updates.requiresConfirmedRelease) { shouldQuit in
            if isWaiting {
                sender.reply(toApplicationShouldTerminate: shouldQuit)
            } else {
                immediate = shouldQuit
            }
        }
        if let immediate { return immediate ? .terminateNow : .terminateCancel }
        isWaiting = true
        return .terminateLater
    }
}

extension FanitoAppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action != #selector(checkForUpdates) || updates.canCheckForUpdates
    }
}
