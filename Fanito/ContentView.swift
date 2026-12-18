import AppKit
import Combine

/// 在点击的屏幕上固定面板上缘，调速区展开时只向下长。
final class FanitoPanel: NSPanel {
    let fontFamily = FanitoFont.family
    private let monitor: SystemMonitor
    private let content: ContentView
    private var anchor = NSPoint.zero
    private var available = NSRect.zero
    private var outsideClick: Any?
    private let isPointerOverStatusItem: () -> Bool
    private let onDismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }

    init(monitor: SystemMonitor, fanController: FanController, updates: UpdateController,
         isPointerOverStatusItem: @escaping () -> Bool, openSettings: @escaping () -> Void,
         onDismiss: (() -> Void)? = nil) {
        self.isPointerOverStatusItem = isPointerOverStatusItem
        self.onDismiss = onDismiss
        self.monitor = monitor
        content = ContentView(monitor: monitor, fanController: fanController, updates: updates, openSettings: openSettings)
        super.init(contentRect: content.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isMovable = false
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        acceptsMouseMovedEvents = true
        animationBehavior = .utilityWindow
        // 系统玻璃的阴影会画到圆角以外，按面板轮廓裁掉，外侧阴影由窗口绘制。
        let radius: CGFloat = 16
        let surface = NSView(frame: content.bounds)
        surface.wantsLayer = true
        surface.layer?.cornerRadius = radius
        surface.layer?.cornerCurve = .continuous
        surface.layer?.masksToBounds = true
        content.autoresizingMask = [.width, .height]
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: content.bounds)
            glass.style = .regular
            glass.cornerRadius = radius
            glass.contentView = content
            glass.autoresizingMask = [.width, .height]
            surface.addSubview(glass)
        } else {
            let background = NSVisualEffectView(frame: content.bounds)
            background.material = .popover
            background.blendingMode = .behindWindow
            background.state = .active
            background.autoresizingMask = [.width, .height]
            background.addSubview(content)
            surface.addSubview(background)
        }
        contentView = surface
        content.onResize = { [weak self] height in
            guard let self else { return }
            let rect = Self.panelFrame(anchor: anchor, visible: available, height: height)
            if frame != rect { setFrame(rect, display: isVisible) }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: self)
    }

    deinit {
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        NotificationCenter.default.removeObserver(self)
    }

    static func panelFrame(anchor: NSPoint, visible: NSRect, height: CGFloat) -> NSRect {
        let x = max(visible.minX, min(anchor.x - 200, visible.maxX - 400))
        let top = min(anchor.y, visible.maxY)
        return NSRect(x: x, y: max(visible.minY, top - height), width: 400, height: height)
    }

    func present(from button: NSStatusBarButton) {
        guard let host = button.window else { return }
        let rect = host.convertToScreen(button.convert(button.bounds, to: nil))
        let pointer = NSEvent.mouseLocation
        let clicked = NSApp.currentEvent?.type == .leftMouseDown || NSApp.currentEvent?.type == .rightMouseDown
        let location = clicked ? pointer : NSPoint(x: rect.midX, y: rect.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) }) ?? host.screen else { return }
        available = screen.visibleFrame
        let menuBottom = screen.frame.maxY - max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        anchor = NSPoint(x: location.x, y: min(available.maxY, menuBottom) - 2)
        monitor.setPanelVisible(true)
        content.start(maxHeight: anchor.y - available.minY - 10)
        makeKeyAndOrderFront(nil)
        // 在全屏空间中面板可能没有键盘焦点，点到别的应用时也要收起。
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in self?.dismissIfOutsideStatusItem()
        }
    }

    @objc private func visibilityChanged() {
        if !isKeyWindow && !occlusionState.contains(.visible) { dismissIfOutsideStatusItem() }
    }

    // 失焦和外部点击可能先于按钮 action 到达，点在菜单栏按钮上时只由按钮切换。
    private func dismissIfOutsideStatusItem() {
        guard monitor.isPanelVisible, !isPointerOverStatusItem() else { return }
        dismiss()
    }

    @discardableResult
    func dismiss() -> Bool {
        guard monitor.isPanelVisible else { return false }
        if let outsideClick { NSEvent.removeMonitor(outsideClick); self.outsideClick = nil }
        monitor.setPanelVisible(false)
        content.stop()
        orderOut(nil)
        onDismiss?()
        return true
    }

    override func resignKey() {
        super.resignKey()
        dismissIfOutsideStatusItem()
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }
    override func performClose(_ sender: Any?) { dismiss() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

final class PanelDocument: NSView {
    override var isFlipped: Bool { true }
    var separators: [CGFloat] = [] {
        didSet { if separators != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        FanitoPalette.line.setFill()
        for y in separators { NSRect(x: 16, y: y, width: 368, height: 0.5).fill() }
    }
}

final class ContentView: NSView {
    override var isFlipped: Bool { true }
    private let monitor: SystemMonitor
    private let fanController: FanController
    private let updates: UpdateController
    private let header: PanelHeader
    private let footer: PanelFooter
    private let scroll = NSScrollView()
    private let document = PanelDocument()
    private let fans: FanControlSection
    private let temperature: TemperatureSection
    private let system: SystemSection
    private let processes: ProcessSection
    private var subscriptions: Set<AnyCancellable> = []
    private var maxHeight: CGFloat = 0
    private var refreshPending = false
    var onResize: ((CGFloat) -> Void)?

    init(monitor: SystemMonitor, fanController: FanController, updates: UpdateController,
         openSettings: @escaping () -> Void) {
        self.monitor = monitor
        self.fanController = fanController
        self.updates = updates
        fans = FanControlSection(fanController: fanController)
        temperature = TemperatureSection(monitor: monitor)
        system = SystemSection(monitor: monitor)
        processes = ProcessSection(monitor: monitor)
        footer = PanelFooter(openSettings: openSettings)
        header = PanelHeader(updates: updates)
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 720))
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.verticalScrollElasticity = .automatic
        scroll.documentView = document
        addSubview(header)
        addSubview(scroll)
        addSubview(footer)
        fans.setFrameOrigin(NSPoint(x: 16, y: 0))
        document.addSubview(fans)
        document.addSubview(temperature)
        document.addSubview(system)
        document.addSubview(processes)
        fans.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fansResized),
                                               name: NSView.frameDidChangeNotification, object: fans)
        temperature.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(chartResized),
                                               name: NSView.frameDidChangeNotification, object: temperature)
        processes.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fansResized),
                                               name: NSView.frameDidChangeNotification, object: processes)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        FanitoPalette.panelDimming.setFill()
        bounds.fill()
    }

    func start(maxHeight: CGFloat) {
        self.maxHeight = maxHeight
        header.refresh()
        footer.refresh(active: true)
        refresh()
        scroll.contentView.scroll(to: .zero)
        // 一次采样会连续发布多个字段。在模型赋值完成后统一读取，不为每个字段重复排版。
        monitor.objectWillChange.merge(with: fanController.objectWillChange)
            .sink { [weak self] in self?.scheduleRefresh() }
            .store(in: &subscriptions)
        updates.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.header.refresh() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.header.refresh()
                self?.footer.refresh(active: true)
                self?.scheduleRefresh()
            }.store(in: &subscriptions)
    }

    func stop() {
        subscriptions.removeAll()
        fans.refresh(active: false)
        temperature.refresh(active: false)
        system.refresh(active: false)
        processes.refresh(active: false)
        footer.refresh(active: false)
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshPending = false
            if monitor.isPanelVisible { refresh() }
        }
    }

    private func refresh() {
        // 设置里关掉的区块不显示，CPU 占用排行关掉时也不再跑 ps。
        let defaults = UserDefaults.standard
        temperature.isHidden = !(defaults.object(forKey: PreferenceKey.showTemperature) as? Bool ?? true)
        processes.isHidden = !(defaults.object(forKey: PreferenceKey.showProcessList) as? Bool ?? true)
        fans.refresh(active: true)
        temperature.refresh(active: !temperature.isHidden)
        system.refresh(active: true)
        processes.refresh(active: !processes.isHidden)
        arrange()
    }

    @objc private func chartResized() {
        guard monitor.isPanelVisible, temperature.frame.height != chartHeight else { return }
        scheduleRefresh()
    }

    // 弹簧动画逐帧改变高度，跟随排版即可，无需重新读取传感器、刷新图表。
    @objc private func fansResized() {
        if monitor.isPanelVisible && window?.isVisible == true { arrange() }
    }

    private var chartHeight: CGFloat = 0

    private func arrange() {
        chartHeight = temperature.frame.height
        // 没有风扇时风扇区隐藏，第一个区块紧接标题栏的分隔线，上方不再多画一条。
        var bottom: CGFloat? = fans.isHidden ? nil : fans.frame.maxY
        var separators: [CGFloat] = []
        func place(_ section: NSView, belowLine offset: CGFloat) {
            if let bottom { separators.append(bottom + 12) }
            section.setFrameOrigin(NSPoint(x: 16, y: bottom.map { $0 + offset } ?? 0))
            bottom = section.frame.maxY
        }
        if !temperature.isHidden { place(temperature, belowLine: 24.5) }
        // 首行标题自带上内边距，区块从分隔线下沿开始。
        place(system, belowLine: 12.5)
        if !processes.isHidden { place(processes, belowLine: 24.5) }
        document.separators = separators
        let height = ceil(bottom ?? 0)
        let visible = min(height, max(1, maxHeight - header.frame.height - footer.frame.height))
        let total = ceil(visible + header.frame.height + footer.frame.height)
        if document.frame.height == height && frame.height == total && scroll.frame.height == visible && window?.isVisible == true {
            return
        }
        onResize?(total)
        document.setFrameSize(NSSize(width: 400, height: height))
        scroll.frame = NSRect(x: 0, y: header.frame.height, width: 400, height: visible)
        footer.setFrameOrigin(NSPoint(x: 16, y: scroll.frame.maxY))
    }
}
