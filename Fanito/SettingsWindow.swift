import AppKit
import Combine

final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private let monitor: SystemMonitor
    private let fanController: FanController
    private let updates: UpdateController
    private var activeWindow: NSWindow?
    private var settingsView: SettingsView?
    private var lastTopLeft: NSPoint?
    private var section = SettingsSection.fans
    private var language = FanitoLocalization.currentLanguage
    private var observations: Set<AnyCancellable> = []
    private var refreshPending = false
    private var opening = false

    var loadedWindow: NSWindow? { activeWindow }

    init(monitor: SystemMonitor, fanController: FanController, updates: UpdateController) {
        self.monitor = monitor
        self.fanController = fanController
        self.updates = updates
        super.init(window: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(becameActive), name: NSApplication.didBecomeActiveNotification, object: NSApp
        )
    }

    required init?(coder: NSCoder) { nil }

    private func createWindow() -> NSWindow {
        let content = SettingsView(frame: NSRect(x: 0, y: 0, width: 640, height: 640))
        let window = NSWindow(
            contentRect: content.frame, styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: true
        )
        self.settingsView = content
        self.activeWindow = window
        self.window = window
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.titlebarSeparatorStyle = .none
        window.titlebarAppearsTransparent = true
        window.initialFirstResponder = nil
        window.backgroundColor = FanitoSettingsTheme.background
        window.contentView = content
        window.toolbarStyle = .preference
        let toolbar = NSToolbar(identifier: "FanitoSettings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsDisplayModeCustomization = false
        window.toolbar = toolbar
        if let lastTopLeft {
            window.setFrameTopLeftPoint(lastTopLeft)
        } else {
            window.center()
        }
        return window
    }

    func open(activate: Bool = true) {
        let window = loadedWindow ?? createWindow()
        opening = activate
        monitor.setSettingsNeedsLiveData(section.needsLiveData)
        monitor.setSettingsOpen(true)
        if activate { NSApp.setActivationPolicy(.regular) }
        if settingsView?.page == nil {
            showSection(section)
        } else {
            refreshPage()
        }
        if activate {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            if NSApp.isActive { opening = false }
        }
    }

    @objc private func becameActive() {
        guard let window = loadedWindow, settingsView?.page != nil else { return }
        if opening {
            window.makeKeyAndOrderFront(nil)
            window.makeMain()
            opening = false
        } else if window.isVisible && !window.isMiniaturized && section == .fans {
            fanController.refreshServiceStatus()
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }
    func windowDidBecomeKey(_ notification: Notification) { updateVisibility() }
    func windowDidResignKey(_ notification: Notification) { updateVisibility() }
    func windowDidChangeScreen(_ notification: Notification) {
        if let page = settingsView?.page { resize(to: page.frame.height) }
    }

    private func updateVisibility() {
        guard let window = loadedWindow, settingsView?.page != nil else { return }
        let visible = window.isKeyWindow || window.occlusionState.contains(.visible)
        monitor.setSettingsOpen(visible)
        if visible { scheduleRefresh() }
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow ?? activeWindow
        if let closing {
            lastTopLeft = NSPoint(x: closing.frame.minX, y: closing.frame.maxY)
        }
        opening = false
        removePage()
        monitor.setSettingsOpen(false)
        NSApp.setActivationPolicy(UserDefaults.standard.bool(forKey: PreferenceKey.showDockIcon) ? .regular : .accessory)
        // 等 AppKit 结束关闭通知栈再释放窗口及其工具栏玻璃图层，避免常驻显存。
        DispatchQueue.main.async { [weak self, weak closing] in
            guard let self, let closing, self.activeWindow === closing, !closing.isVisible else { return }
            self.releaseWindow(closing)
        }
    }

    private func releaseWindow(_ window: NSWindow) {
        window.delegate = nil
        window.toolbar = nil
        window.contentView = nil
        activeWindow = nil
        self.window = nil
        settingsView = nil
    }

    private func removePage() {
        observations.removeAll()
        loadedWindow?.makeFirstResponder(nil)
        settingsView?.page?.didHide()
        settingsView?.page = nil
    }

    private func showSection(_ newSection: SettingsSection) {
        guard let window = loadedWindow, let settingsView else { return }
        removePage()
        section = newSection
        window.toolbar?.selectedItemIdentifier = section.id
        window.title = FanitoLocalization.string("Settings")
        if language != FanitoLocalization.currentLanguage {
            language = FanitoLocalization.currentLanguage
            for item in window.toolbar?.items ?? [] {
                if let page = SettingsSection(rawValue: item.itemIdentifier.rawValue) { item.label = page.title }
            }
        }
        monitor.setSettingsNeedsLiveData(section.needsLiveData)
        let page: SettingsPage = switch section {
        case .fans: FanSettings(monitor: monitor, fanController: fanController, updates: updates)
        case .display: DisplaySettings(monitor: monitor, fanController: fanController, updates: updates)
        case .alerts: AlertSettings(monitor: monitor, fanController: fanController, updates: updates)
        case .general: GeneralSettings(monitor: monitor, fanController: fanController, updates: updates)
        case .about: AboutSettings(monitor: monitor, fanController: fanController, updates: updates)
        }
        page.heightDidChange = { [weak self] height, animate in self?.resize(to: height, animated: animate) }
        settingsView.page = page
        page.didShow()
        page.refresh()

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &observations)
        if section.needsLiveData { observe(monitor.objectWillChange) }
        if section == .fans { observe(fanController.objectWillChange) }
        if section == .about { observe(updates.objectWillChange) }
    }

    private func observe(_ changes: ObservableObjectPublisher) {
        changes.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &observations)
    }

    // 多个 @Published 在同一次采样里依次变化，下一轮统一读最终值。
    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshPending = false
            guard let window = loadedWindow, settingsView?.page != nil,
                  window.isKeyWindow || window.occlusionState.contains(.visible) else { return }
            refreshPage()
        }
    }

    private func refreshPage() {
        if language != FanitoLocalization.currentLanguage {
            showSection(section)
        } else {
            settingsView?.page?.refresh()
        }
    }

    // 短页随内容收缩，长页限高滚动，切换时保持工具栏原地不动。
    private func resize(to height: CGFloat, animated: Bool = true) {
        guard let window = loadedWindow else { return }
        let top = window.frame.maxY
        let rect = NSRect(x: 0, y: 0, width: 640, height: min(640, height))
        var frame = window.frameRect(forContentRect: rect)
        frame.origin = NSPoint(x: window.frame.minX, y: top - frame.height)
        if let screen = window.screen {
            frame.size.height = min(frame.height, screen.visibleFrame.height)
            frame.origin.y = max(screen.visibleFrame.minY, top - frame.height)
        }
        frame = window.constrainFrameRect(frame, to: window.screen)
        guard window.frame != frame else { return }
        let animate = animated && window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: animate)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsSection.allCases.map(\.id)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let section = SettingsSection(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = section.title
        item.image = section.icon
        item.target = self
        item.action = #selector(selectSection(_:))
        return item
    }

    @objc private func selectSection(_ item: NSToolbarItem) {
        guard let next = SettingsSection(rawValue: item.itemIdentifier.rawValue), section != next else { return }
        showSection(next)
    }
}
