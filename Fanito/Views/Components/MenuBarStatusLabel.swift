import AppKit
import Combine

final class MenuBarStatusLabel {
    private let monitor: SystemMonitor
    private let button: NSStatusBarButton
    private let overlays = MenuBarStatusOverlays()
    private var subscriptions: Set<AnyCancellable> = []
    private var item: MenuBarStrip.Item?

    private struct Preferences: Equatable {
        let value = UserDefaults.standard.string(forKey: PreferenceKey.menuBarValue).flatMap(MenuBarValue.init) ?? .fanSpeed
        let style = UserDefaults.standard.string(forKey: PreferenceKey.menuBarStyle).flatMap(MenuBarDisplayStyle.init) ?? .iconValue
        let fan = UserDefaults.standard.string(forKey: PreferenceKey.menuBarFanValue).flatMap(MenuBarFanValue.init) ?? .fastest
        let language = FanitoLocalization.currentLanguage
        let temperatureUnit = TemperatureUnit.current
        let fontFamily = FanitoFont.family
    }
    private var preferences = Preferences()

    init(monitor: SystemMonitor, button: NSStatusBarButton) {
        self.monitor = monitor
        self.button = button
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        monitor.feed.$snapshot.sink { [weak self] _ in
            self?.refresh()
        }.store(in: &subscriptions)

        let center = NotificationCenter.default
        center.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                let next = Preferences()
                guard let self, preferences != next else { return }
                preferences = next
                refresh()
            }.store(in: &subscriptions)
        MenuBarMotionPlayback.shared.$isPaused.dropFirst().sink { [weak self] paused in
            self?.updateOverlays(isPaused: paused)
        }.store(in: &subscriptions)
        center.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: center.publisher(for: NSWindow.didChangeScreenNotification)
                .filter { [weak button] in ($0.object as? NSWindow) === button?.window })
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .sink { [weak self] _ in
                self?.updateOverlays(isPaused: MenuBarMotionPlayback.shared.isPaused)
            }.store(in: &subscriptions)
    }

    private func refresh() {
        let next = MenuBarStrip.Item(
            preferences.value, style: preferences.style, fanValue: preferences.fan,
            monitor: monitor, language: preferences.language, temperatureUnit: preferences.temperatureUnit
        )
        let previous = item
        item = next
        // 改按钮图片会重画所有屏幕的菜单栏副本。单独变转速时只调图层时间。
        let redraw = !next.hasSameImage(as: previous)
        if redraw {
            button.image = MenuBarGraphRenderer(item: next).image(includesFanIcon: false)
        }
        if redraw || previous?.name != next.name {
            button.setAccessibilityLabel(next.accessibilityLabel)
        }
        if redraw || previous?.fanTurnsPerSecond != next.fanTurnsPerSecond || (next.style.showsIcon && overlays.needsAttachment) {
            updateOverlays(isPaused: MenuBarMotionPlayback.shared.isPaused)
        }
    }

    var isPointerOverStatusItem: Bool {
        let pointer = NSEvent.mouseLocation
        return MenuBarStatusOverlays.roots(for: button).contains { root in
            root.window?.frame.contains(pointer) == true
        }
    }

    private func updateOverlays(isPaused: Bool) {
        guard let placement = item?.fanPlacement else {
            overlays.removeAll()
            return
        }
        overlays.update(button: button, placement: placement, isPaused: isPaused)
    }
}

/// 菜单栏里的一项：风扇图标（或小图表）加一个数值；设置页的预览也用它
final class MenuBarStrip: NSImageView {
    struct Item: Equatable {
        let name: String
        let value: String
        let style: MenuBarDisplayStyle
        let graph: [Double]
        let fontFamily = FanitoFont.family
        /// 显示图标时风扇按实际转速转；其余样式为 nil
        let fanTurnsPerSecond: Double?

        init(
            _ shown: MenuBarValue, style: MenuBarDisplayStyle, fanValue: MenuBarFanValue,
            monitor: SystemMonitor, language: AppLanguage, temperatureUnit: TemperatureUnit = .current
        ) {
            let snapshot = monitor.snapshot
            let fanRPM = fanValue.rpm(of: snapshot.power.fans)
            name = shown.title(language: language)
            value = Self.text(shown, snapshot: snapshot, fanRPM: fanRPM, showsUnit: style == .value,
                              temperatureUnit: temperatureUnit)
            self.style = style
            graph = style.showsGraph ? Self.history(shown, fanValue: fanValue, monitor: monitor) : []
            fanTurnsPerSecond = style.showsIcon ? MenuBarFanSpeed.turnsPerSecond(rpm: fanRPM ?? 0) : nil
        }

        var accessibilityLabel: String { "\(name) \(value)" }
        var fanPlacement: MenuBarFanPlacement? {
            fanTurnsPerSecond.map { MenuBarFanPlacement(origin: 0, turnsPerSecond: $0) }
        }

        func hasSameImage(as other: Item?) -> Bool {
            style == other?.style && value == other?.value && fontFamily == other?.fontFamily && graph == other?.graph
        }

        /// 转速只在「只显示数值」时带上 rpm，其余有图标或图表说明是什么
        static func text(_ shown: MenuBarValue, snapshot: SystemSnapshot, fanRPM: Double?,
                         showsUnit: Bool, temperatureUnit: TemperatureUnit) -> String {
            switch shown {
            case .fanSpeed: fanRPM.map { "\(Int($0.rounded()))" + (showsUnit ? " rpm" : "") } ?? "—"
            case .power: snapshot.power.systemLoadWatts.map { "\(Int($0.rounded())) W" } ?? "—"
            case .temperature: hotterChip(snapshot.power.cpuTemperatureCelsius, snapshot.power.gpuTemperatureCelsius)
                .map { PanelFormat.degrees($0, unit: temperatureUnit, showUnit: true) } ?? "—"
            }
        }

        private static let graphPointCount = 18

        private static func history(_ shown: MenuBarValue, fanValue: MenuBarFanValue, monitor: SystemMonitor) -> [Double] {
            switch shown {
            case .fanSpeed: recentValues(monitor.thermalHistory) { fanValue.rpm($0.fanRPM) }
            case .power: Array(monitor.powerHistory.suffix(graphPointCount))
            case .temperature: recentValues(monitor.thermalHistory) { hotterChip($0.cpu, $0.gpu) }
            }
        }

        /// 缺失读数不占图表点位，倒序取满再恢复时间顺序。
        static func recentValues(
            _ history: [SystemMonitor.ThermalSample], value: (SystemMonitor.ThermalSample) -> Double?
        ) -> [Double] {
            var result: [Double] = []
            result.reserveCapacity(graphPointCount)
            for sample in history.reversed() {
                if let reading = value(sample) { result.append(reading) }
                if result.count == graphPointCount { break }
            }
            result.reverse()
            return result
        }

        /// 温度取 CPU、GPU 较高者，和强冷曲线用的温度来源一致
        private static func hotterChip(_ cpu: Double?, _ gpu: Double?) -> Double? {
            if let cpu, let gpu { return max(cpu, gpu) }
            return cpu ?? gpu
        }
    }

    private let overlay: MenuBarFanOverlayView?
    private var playback: AnyCancellable?
    private var currentItem: Item?

    init(item: Item, playsFan: Bool = true) {
        overlay = playsFan ? MenuBarFanOverlayView() : nil
        super.init(frame: .zero)
        imageScaling = .scaleNone
        contentTintColor = .labelColor
        if let overlay {
            addSubview(overlay)
            playback = MenuBarMotionPlayback.shared.$isPaused.dropFirst().sink { [weak self] paused in
                guard let self else { return }
                self.overlay?.update(currentItem?.fanPlacement, isPaused: paused)
            }
        }
        update(item: item)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(item: Item) {
        guard currentItem != item else { return }
        if !item.hasSameImage(as: currentItem) {
            let renderer = MenuBarGraphRenderer(item: item)
            image = renderer.image(includesFanIcon: overlay == nil)
            setFrameSize(renderer.size)
            overlay?.frame = bounds
        }
        currentItem = item
        setAccessibilityLabel(item.accessibilityLabel)
        overlay?.update(item.fanPlacement, isPaused: MenuBarMotionPlayback.shared.isPaused)
    }
}

private struct MenuBarGraphRenderer {
    private static let graphSize = NSSize(width: 22, height: 12)
    private static let graphTextSpacing: CGFloat = 4
    // NSImage 会延迟绘制，按测量时的同一份字体属性画，避免切换字体后旧图被截断。
    private let valueAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.fanitoDigits(ofSize: 12, weight: .semibold),
        .foregroundColor: NSColor.black,
    ]

    let size: NSSize
    private let graph: [Double]?
    private let showsIcon: Bool
    private let graphicWidth: CGFloat
    private let text: String
    private let textSize: NSSize

    init(item: MenuBarStrip.Item) {
        graph = item.style.showsGraph ? item.graph : nil
        showsIcon = item.style.showsIcon
        graphicWidth = showsIcon ? MenuBarIcon.size.width : graph == nil ? 0 : Self.graphSize.width
        text = item.value
        textSize = (text as NSString).size(withAttributes: valueAttributes)
        let width = graphicWidth + (graphicWidth > 0 ? Self.graphTextSpacing : 0) + textSize.width
        size = NSSize(width: max(1, ceil(width)), height: 16)
    }

    /// `includesFanIcon` 为 false 时风扇图标留空，由动画图层在原位置绘制
    func image(includesFanIcon: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: false) { [self] bounds in
            if let graph {
                Self.drawGraph(graph, in: NSRect(
                    x: 0, y: bounds.midY - Self.graphSize.height / 2,
                    width: Self.graphSize.width, height: Self.graphSize.height
                ))
            } else if showsIcon, includesFanIcon {
                let icon = MenuBarIcon.fanImage(side: MenuBarIcon.size.width)
                icon.draw(in: NSRect(x: 0, y: bounds.midY - icon.size.height / 2,
                                     width: icon.size.width, height: icon.size.height))
            }
            let textX = graphicWidth > 0 ? graphicWidth + Self.graphTextSpacing : 0
            let textY = bounds.midY - textSize.height / 2
            (text as NSString).draw(
                at: NSPoint(x: textX, y: showsIcon ? textY : floor(textY)),
                withAttributes: valueAttributes
            )
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawGraph(_ values: [Double], in bounds: NSRect) {
        guard !values.isEmpty else { return }
        let minimum = values.min() ?? 0
        let maximum = values.max() ?? minimum
        let horizontalInset: CGFloat = 1
        let verticalInset: CGFloat = 1
        let drawingWidth = max(0, bounds.width - horizontalInset * 2)
        let drawingHeight = max(0, bounds.height - verticalInset * 2)
        let path = NSBezierPath()
        path.lineWidth = 1.2
        path.lineCapStyle = .round
        path.lineJoinStyle = .round

        for (index, value) in values.enumerated() {
            let fraction = maximum > minimum ? (value - minimum) / (maximum - minimum) : 0.5
            let x = bounds.minX + horizontalInset
                + drawingWidth * CGFloat(index) / CGFloat(max(1, values.count - 1))
            let y = bounds.minY + verticalInset + drawingHeight * CGFloat(fraction)
            let point = NSPoint(x: x, y: y)
            if index == 0 {
                path.move(to: point)
            } else {
                path.line(to: point)
            }
        }

        if values.count == 1 {
            path.line(to: NSPoint(x: bounds.maxX - horizontalInset, y: path.currentPoint.y))
        }
        NSColor.black.setStroke()
        path.stroke()
    }
}

private final class MenuBarStatusOverlays {
    private var views: [ObjectIdentifier: MenuBarFanOverlayView] = [:]
    private var pendingUpdate: DispatchWorkItem?
    var needsAttachment: Bool { views.isEmpty }

    func update(button: NSStatusBarButton, placement: MenuBarFanPlacement, isPaused: Bool) {
        pendingUpdate?.cancel()
        // 等按钮按新图片宽度完成布局再对齐图层。
        let work = DispatchWorkItem { [weak self, weak button] in
            guard let button else { return }
            self?.attach(button: button, placement: placement, isPaused: isPaused)
        }
        pendingUpdate = work
        DispatchQueue.main.async(execute: work)
    }

    func removeAll() {
        pendingUpdate?.cancel()
        pendingUpdate = nil
        views.values.forEach { $0.removeFromSuperview() }
        views.removeAll()
    }

    // 仅显示数值时也有副屏按钮，不能依赖动画图层判断点击区域。
    static func roots(for button: NSStatusBarButton) -> [NSView] {
        guard let primary = button.window else { return [] }
        return [button] + NSApp.windows.compactMap { window in
            guard window !== primary, type(of: window) == type(of: primary),
                  window.isVisible, window.screen != nil else { return nil }
            return window.contentView
        }
    }

    private func attach(button: NSStatusBarButton, placement: MenuBarFanPlacement, isPaused: Bool) {
        guard let primary = button.window, let size = button.image?.size else { return }

        let roots = Self.roots(for: button)
        let active = Set(roots.map(ObjectIdentifier.init))
        for key in views.keys where !active.contains(key) {
            views.removeValue(forKey: key)?.removeFromSuperview()
        }

        for root in roots {
            let key = ObjectIdentifier(root)
            let overlay: MenuBarFanOverlayView
            if let existing = views[key] {
                overlay = existing
            } else {
                overlay = MenuBarFanOverlayView()
                overlay.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
                root.addSubview(overlay, positioned: .above, relativeTo: nil)
                views[key] = overlay
            }
            let scale = root.window?.backingScaleFactor ?? 1
            overlay.frame = CGRect(
                x: ((root.bounds.midX - size.width / 2) * scale).rounded() / scale,
                y: ((root.bounds.midY - size.height / 2) * scale).rounded() / scale,
                width: size.width,
                height: size.height
            )
            // 承载按钮的原窗口随菜单栏焦点移动，其余窗口显示系统复制出来的菜单栏。
            let surface: MenuBarFanSurface = root === button && primary.screen != nil
                ? .activeMenuBar : .inactiveMenuBar
            overlay.update(placement, isPaused: isPaused, surface: surface)
        }
    }
}
